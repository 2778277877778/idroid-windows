// SPDX-License-Identifier: GPL-3.0-or-later
using System.Buffers.Binary;
using System.Collections.Concurrent;

namespace iDroidWin.Tests;

/// <summary>
/// Protocol tests against the real <see cref="PanelClient"/> over a loopback mock panel
/// server, plus the strictness of the reader on malformed headers.
/// </summary>
internal static class PanelClientTests
{
    public static IEnumerable<TestCase> Cases()
    {
        yield return new TestCase("IDFB_Decode_2x2_RgbaToBgra_SequenceDimensions", FrameDecode);
        yield return new TestCase("IDPW_PowerDecode_OnOff", PowerDecode);
        yield return new TestCase("IDSR_SensorRateDecode_OnOff", SensorRateDecode);
        yield return new TestCase("IDTC_Touch_Exact20Bytes", TouchMessage);
        yield return new TestCase("IDKY_Key_Exact20Bytes_DownUp", KeyMessage);
        yield return new TestCase("IDCR_Wheel_Exact20Bytes", WheelMessage);
        yield return new TestCase("IDTM_TimeNow_NonZeroAndMonotonic", TimeMessage);
        yield return new TestCase("IDFB_Malformed_ZeroDimensions_Disconnects", MalformedZeroSize);
        yield return new TestCase("IDFB_Oversized_16384x16384_NoHugeAllocation", OversizedFrame);
        yield return new TestCase("Header_UnknownMagic_Disconnects", UnknownMagic);
    }

    // RGBA rows as the kernel's hostlink.h sends them: red, green, blue, white.
    private static readonly byte[] TwoByTwoRgba =
    {
        255, 0, 0, 255,
        0, 255, 0, 255,
        0, 0, 255, 255,
        255, 255, 255, 255,
    };

    // The same pixels after PanelClient's in-place R/B swap for a 32bpp DIB.
    private static readonly byte[] TwoByTwoBgra =
    {
        0, 0, 255, 255,
        0, 255, 0, 255,
        255, 0, 0, 255,
        255, 255, 255, 255,
    };

    private static string? FrameDecode()
    {
        using var endpoint = new PanelEndpoint();
        using var client = new PanelClient();
        var frameSeen = new ManualResetEventSlim();
        FrameData? frame = null;
        string? disconnect = null;
        client.FrameReceived += received =>
        {
            frame = received;
            frameSeen.Set();
        };
        client.Disconnected += message => disconnect = message;

        var server = Task.Run(() =>
        {
            using var connection = endpoint.Accept(TimeSpan.FromSeconds(10));
            var stream = connection.GetStream();
            stream.Write(Wire.Header(WireMagic.Frame, 2, 2, 42));
            stream.Write(TwoByTwoRgba);
            stream.Flush();
            Thread.Sleep(200); // keep the link open until the client has decoded the frame
        });

        client.Connect("127.0.0.1", endpoint.Port);
        if (!frameSeen.Wait(TimeSpan.FromSeconds(5)))
            throw new TestFailureException($"no IDFB frame was decoded; disconnect: {disconnect ?? "none"}");
        server.Wait(TimeSpan.FromSeconds(2));

        var f = frame ?? throw new TestFailureException("FrameReceived fired without frame data");
        Check.Equal(2, f.Width, "frame width");
        Check.Equal(2, f.Height, "frame height");
        Check.Equal(42u, f.Sequence, "frame sequence");
        Check.Equal(16, f.Pixels.Length, "frame byte count (width * height * 4)");
        Check.Bytes(TwoByTwoBgra, f.Pixels, "RGBA8 -> BGRA8 conversion");
        return $"2x2 seq={f.Sequence} pixels=[{Check.Hex(f.Pixels)}]";
    }

    private static string? PowerDecode()
    {
        using var endpoint = new PanelEndpoint();
        using var client = new PanelClient();
        var powers = new ConcurrentQueue<(bool On, int Hz)>();
        string? disconnect = null;
        client.PowerChanged += (on, hz) => powers.Enqueue((on, hz));
        client.Disconnected += message => disconnect = message;

        var server = Task.Run(() =>
        {
            using var connection = endpoint.Accept(TimeSpan.FromSeconds(10));
            var stream = connection.GetStream();
            stream.Write(Wire.Header(WireMagic.Power, 1, 60, 0)); // on, 60 Hz
            stream.Write(Wire.Header(WireMagic.Power, 0, 0, 0));  // off
            stream.Flush();
            Thread.Sleep(200);
        });

        client.Connect("127.0.0.1", endpoint.Port);
        TestWait.Until(() => powers.Count >= 2, TimeSpan.FromSeconds(5),
            $"IDPW messages were not decoded; disconnect: {disconnect ?? "none"}");
        server.Wait(TimeSpan.FromSeconds(2));

        var received = powers.ToArray();
        Check.Equal(2, received.Length, "IDPW message count");
        Check.Equal(true, received[0].On, "first IDPW on flag");
        Check.Equal(60, received[0].Hz, "first IDPW refresh rate");
        Check.Equal(false, received[1].On, "second IDPW on flag");
        Check.Equal(0, received[1].Hz, "second IDPW refresh rate");
        return "IDPW decoded: on/60Hz, off/0Hz";
    }

    private static string? SensorRateDecode()
    {
        using var endpoint = new PanelEndpoint();
        using var client = new PanelClient();
        var rates = new ConcurrentQueue<(int Sensor, int Microseconds)>();
        string? disconnect = null;
        client.SensorRate += (sensor, us) => rates.Enqueue((sensor, us));
        client.Disconnected += message => disconnect = message;

        var server = Task.Run(() =>
        {
            using var connection = endpoint.Accept(TimeSpan.FromSeconds(10));
            var stream = connection.GetStream();
            stream.Write(Wire.Header(WireMagic.SensorRate, 1, 10000, 0)); // accelerometer, 10 ms
            stream.Write(Wire.Header(WireMagic.SensorRate, 3, 0, 0));     // magnetometer off
            stream.Flush();
            Thread.Sleep(200);
        });

        client.Connect("127.0.0.1", endpoint.Port);
        TestWait.Until(() => rates.Count >= 2, TimeSpan.FromSeconds(5),
            $"IDSR messages were not decoded; disconnect: {disconnect ?? "none"}");
        server.Wait(TimeSpan.FromSeconds(2));

        var received = rates.ToArray();
        Check.Equal(2, received.Length, "IDSR message count");
        Check.Equal(1, received[0].Sensor, "first IDSR sensor");
        Check.Equal(10000, received[0].Microseconds, "first IDSR interval");
        Check.Equal(3, received[1].Sensor, "second IDSR sensor");
        Check.Equal(0, received[1].Microseconds, "second IDSR interval");
        return "IDSR decoded: sensor 1/10000us, sensor 3/0us";
    }

    private static string? TouchMessage()
    {
        var message = Wire.CaptureMessages(
            client => client.Touch(finger: 3, phase: 2, x: 0.125f, y: 0.875f),
            count: 1,
            label: "IDTC")[0];

        // 'IDTC', finger 3, phase 2, f32 0.125f, f32 0.875f -- all little-endian.
        byte[] expected =
        {
            0x49, 0x44, 0x54, 0x43,
            0x03, 0x00, 0x00, 0x00,
            0x02, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x3E,
            0x00, 0x00, 0x60, 0x3F,
        };
        Check.Equal(20, message.Length, "IDTC message length");
        Check.Bytes(expected, message, "IDTC bytes");
        Check.Equal(3u, BinaryPrimitives.ReadUInt32LittleEndian(message.AsSpan(4)), "IDTC finger");
        Check.Equal(2u, BinaryPrimitives.ReadUInt32LittleEndian(message.AsSpan(8)), "IDTC phase");
        Check.Close(0.125f, BinaryPrimitives.ReadSingleLittleEndian(message.AsSpan(12)), 1e-6f, "IDTC x");
        Check.Close(0.875f, BinaryPrimitives.ReadSingleLittleEndian(message.AsSpan(16)), 1e-6f, "IDTC y");
        return $"20 bytes [{Check.Hex(message)}]";
    }

    private static string? KeyMessage()
    {
        var messages = Wire.CaptureMessages(
            client =>
            {
                client.Key(usagePage: 0x0C, usage: 0xE9, down: true);  // consumer VolumeUp
                client.Key(usagePage: 0x0C, usage: 0xE9, down: false); // release
            },
            count: 2,
            label: "IDKY");

        byte[] down =
        {
            0x49, 0x44, 0x4B, 0x59,
            0x0C, 0x00, 0x00, 0x00,
            0xE9, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        };
        byte[] up =
        {
            0x49, 0x44, 0x4B, 0x59,
            0x0C, 0x00, 0x00, 0x00,
            0xE9, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        };
        Check.Equal(20, messages[0].Length, "IDKY down message length");
        Check.Equal(20, messages[1].Length, "IDKY up message length");
        Check.Bytes(down, messages[0], "IDKY down bytes");
        Check.Bytes(up, messages[1], "IDKY up bytes");

        Check.Equal(0x0Cu, BinaryPrimitives.ReadUInt32LittleEndian(messages[0].AsSpan(4)), "IDKY usage page");
        Check.Equal(0xE9u, BinaryPrimitives.ReadUInt32LittleEndian(messages[0].AsSpan(8)), "IDKY usage");
        Check.Equal(1u, BinaryPrimitives.ReadUInt32LittleEndian(messages[0].AsSpan(12)), "IDKY down flag");
        Check.Equal(0u, BinaryPrimitives.ReadUInt32LittleEndian(messages[1].AsSpan(12)), "IDKY up flag");
        return $"down=[{Check.Hex(messages[0])}] up=[{Check.Hex(messages[1])}]";
    }

    private static string? WheelMessage()
    {
        var message = Wire.CaptureMessages(
            client => client.Wheel(-1.5f),
            count: 1,
            label: "IDCR")[0];

        byte[] expected =
        {
            0x49, 0x44, 0x43, 0x52,
            0x00, 0x00, 0xC0, 0xBF, // -1.5f little-endian
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        };
        Check.Equal(20, message.Length, "IDCR message length");
        Check.Bytes(expected, message, "IDCR bytes");
        Check.Close(-1.5f, BinaryPrimitives.ReadSingleLittleEndian(message.AsSpan(4)), 1e-6f, "IDCR amount");
        return $"20 bytes [{Check.Hex(message)}]";
    }

    private static string? TimeMessage()
    {
        var messages = Wire.CaptureMessages(
            client =>
            {
                client.TimeNow();
                Thread.Sleep(20);
                client.TimeNow();
            },
            count: 2,
            label: "IDTM");

        byte[] magic = { 0x49, 0x44, 0x54, 0x4D };
        ulong first = 0;
        ulong second = 0;
        for (int i = 0; i < messages.Length; i++)
        {
            Check.Equal(20, messages[i].Length, $"IDTM message {i} length");
            Check.Bytes(magic, messages[i].AsSpan(0, 4), $"IDTM message {i} magic");
            Check.Equal(0UL, BinaryPrimitives.ReadUInt64LittleEndian(messages[i].AsSpan(12)), $"IDTM message {i} reserved field");
            ulong nanoseconds = BinaryPrimitives.ReadUInt64LittleEndian(messages[i].AsSpan(4));
            if (i == 0) first = nanoseconds;
            else second = nanoseconds;
        }
        Check.True(first != 0, "IDTM timestamp must be nonzero");
        Check.True(second != 0, "second IDTM timestamp must be nonzero");
        Check.True(second > first, $"IDTM timestamps must increase (monotonic): {first} then {second}");
        return $"ns1={first}, ns2={second} (+{second - first})";
    }

    private static string? MalformedZeroSize() => ExpectRejectedHeader(
        Wire.Header(WireMagic.Frame, 0, 0, 1),
        "implausible frame size",
        "IDFB with 0x0 dimensions");

    private static string? UnknownMagic() => ExpectRejectedHeader(
        Wire.Header(0xDEADBEEF, 0, 0, 0),
        "unknown panel header",
        "unknown header magic");

    private static string? ExpectRejectedHeader(byte[] header, string expectedReason, string description)
    {
        using var endpoint = new PanelEndpoint();
        using var client = new PanelClient();
        var disconnected = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        bool frameSeen = false;
        client.FrameReceived += _ => frameSeen = true;
        client.Disconnected += message => disconnected.TrySetResult(message);

        var server = Task.Run(() =>
        {
            using var connection = endpoint.Accept(TimeSpan.FromSeconds(10));
            var stream = connection.GetStream();
            stream.Write(header);
            stream.Flush();
            Thread.Sleep(250); // leave the link open so the client, not EOF, rejects it
        });

        client.Connect("127.0.0.1", endpoint.Port);
        if (!disconnected.Task.Wait(TimeSpan.FromSeconds(5)))
            throw new TestFailureException($"{description}: client did not disconnect");
        server.Wait(TimeSpan.FromSeconds(2));

        string reason = disconnected.Task.Result;
        Check.False(frameSeen, $"{description}: no frame may be delivered");
        Check.Contains(reason, expectedReason, $"{description}: disconnect reason");
        TestWait.Until(() => !client.Connected, TimeSpan.FromSeconds(2),
            $"{description}: Connected must become false after the reader stops");
        return $"{description} rejected: {reason}";
    }

    private static string? OversizedFrame()
    {
        using var endpoint = new PanelEndpoint();
        using var client = new PanelClient();
        var serverReady = new ManualResetEventSlim();
        var sendHeader = new ManualResetEventSlim();
        var disconnected = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        bool frameSeen = false;
        client.FrameReceived += _ => frameSeen = true;
        client.Disconnected += message => disconnected.TrySetResult(message);

        var server = Task.Run(() =>
        {
            using var connection = endpoint.Accept(TimeSpan.FromSeconds(10));
            var stream = connection.GetStream();
            serverReady.Set();
            sendHeader.Wait(TimeSpan.FromSeconds(5));
            // 16384x16384x4 = 1 GiB, over PanelClient's 512 MiB ceiling.  A correct client
            // rejects it from the 16-byte header, before allocating the pixel buffer.
            stream.Write(Wire.Header(WireMagic.Frame, 16384, 16384, 1));
            stream.Flush();
            Thread.Sleep(300);
        });

        client.Connect("127.0.0.1", endpoint.Port);
        if (!serverReady.Wait(TimeSpan.FromSeconds(5)))
            throw new TestFailureException("oversized header: loopback server did not accept the panel connection");

        long allocatedBefore = GC.GetTotalAllocatedBytes(precise: true);
        sendHeader.Set();
        if (!disconnected.Task.Wait(TimeSpan.FromSeconds(5)))
            throw new TestFailureException("oversized header: client did not disconnect");
        long allocatedAfter = GC.GetTotalAllocatedBytes(precise: true);
        server.Wait(TimeSpan.FromSeconds(2));

        string reason = disconnected.Task.Result;
        long allocated = allocatedAfter - allocatedBefore;
        Check.False(frameSeen, "oversized header: no frame may be delivered");
        Check.Contains(reason, "implausible frame size", "oversized header: disconnect reason");
        // Sanity bound: a correct rejection allocates a few hundred bytes (the exception
        // and event plumbing).  Allocating the 1 GiB payload would be far above this.
        Check.True(allocated < 4L * 1024 * 1024,
            $"oversized header: client allocated {allocated:N0} bytes while rejecting a 16384x16384 frame; expected rejection without a huge buffer");
        TestWait.Until(() => !client.Connected, TimeSpan.FromSeconds(2),
            "oversized header: Connected must become false after the reader stops");
        return $"rejected without allocating the payload ({allocated:N0} bytes allocated); {reason}";
    }
}
