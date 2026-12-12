// SPDX-License-Identifier: GPL-3.0-or-later
using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;

namespace iDroidWin.Tests;

/// <summary>
/// The panel-link magics spelled as their four ASCII bytes, so the tests pin the wire
/// contract independently of the uint constants in PanelClient.
/// </summary>
internal static class WireMagic
{
    public static readonly uint Frame = Ascii('I', 'D', 'F', 'B');
    public static readonly uint Power = Ascii('I', 'D', 'P', 'W');
    public static readonly uint SensorRate = Ascii('I', 'D', 'S', 'R');
    public static readonly uint Touch = Ascii('I', 'D', 'T', 'C');
    public static readonly uint Key = Ascii('I', 'D', 'K', 'Y');
    public static readonly uint Wheel = Ascii('I', 'D', 'C', 'R');
    public static readonly uint Time = Ascii('I', 'D', 'T', 'M');

    private static uint Ascii(char a, char b, char c, char d) =>
        (uint)(a | (b << 8) | (c << 16) | (d << 24));
}

/// <summary>A loopback TCP endpoint that accepts exactly one panel client.</summary>
internal sealed class PanelEndpoint : IDisposable
{
    private readonly TcpListener _listener;
    private readonly Task<TcpClient> _accept;

    public int Port { get; }

    public PanelEndpoint()
    {
        _listener = new TcpListener(IPAddress.Loopback, 0);
        _listener.Start();
        Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
        _accept = _listener.AcceptTcpClientAsync();
        // Observe a failed accept if Dispose wins the race with a late connect.
        _ = _accept.ContinueWith(
            task => _ = task.Exception,
            CancellationToken.None,
            TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously,
            TaskScheduler.Default);
    }

    public TcpClient Accept(TimeSpan timeout)
    {
        if (!_accept.Wait(timeout)) throw new TimeoutException("panel client did not connect");
        return _accept.Result;
    }

    public void Dispose()
    {
        try { _listener.Stop(); } catch { }
        try
        {
            if (_accept.IsCompletedSuccessfully) _accept.Result.Dispose();
        }
        catch { }
    }
}

internal static class Wire
{
    /// <summary>A 16-byte little-endian server header.</summary>
    public static byte[] Header(uint magic, uint a = 0, uint b = 0, uint c = 0)
    {
        var header = new byte[16];
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(0), magic);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(4), a);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(8), b);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(12), c);
        return header;
    }

    public static void ReadExactly(Stream stream, Span<byte> destination)
    {
        int offset = 0;
        while (offset < destination.Length)
        {
            int read = stream.Read(destination[offset..]);
            if (read <= 0) throw new EndOfStreamException("panel connection closed while reading");
            offset += read;
        }
    }

    /// <summary>
    /// Connects a real PanelClient to a loopback server, invokes <paramref name="send"/>,
    /// and returns the raw 20-byte messages the server received.  When
    /// <paramref name="assertNoExtraBytes"/> is set, it also blocks for 300 ms afterwards and
    /// fails if any further byte arrives: each client call must produce exactly one 20-byte
    /// message and nothing more.
    /// </summary>
    public static byte[][] CaptureMessages(
        Action<PanelClient> send,
        int count,
        string label,
        bool assertNoExtraBytes = true)
    {
        using var endpoint = new PanelEndpoint();
        using var client = new PanelClient();
        var serverConnected = new ManualResetEventSlim();
        var serverDone = new ManualResetEventSlim();
        Exception? serverFailure = null;
        var messages = new byte[count][];

        var server = Task.Run(() =>
        {
            try
            {
                using var connection = endpoint.Accept(TimeSpan.FromSeconds(10));
                using var stream = connection.GetStream();
                serverConnected.Set();
                for (int i = 0; i < count; i++)
                {
                    var buffer = new byte[20];
                    ReadExactly(stream, buffer);
                    messages[i] = buffer;
                }
                if (assertNoExtraBytes && ExtraByteArrived(stream, milliseconds: 300))
                    throw new TestFailureException(
                        $"{label}: the client sent more than {count} x 20 bytes (one message per call expected)");
                serverDone.Set();
            }
            catch (Exception ex)
            {
                serverFailure = ex;
                serverDone.Set();
            }
        });

        try
        {
            client.Connect("127.0.0.1", endpoint.Port);
            if (!serverConnected.Wait(TimeSpan.FromSeconds(5)))
                throw new TestFailureException($"{label}: loopback server did not accept the panel connection");
            send(client);
            if (!serverDone.Wait(TimeSpan.FromSeconds(8)))
                throw new TestFailureException($"{label}: loopback server did not receive {count} message(s) in time");
            server.Wait(TimeSpan.FromSeconds(2));
        }
        finally
        {
            client.Dispose();
            endpoint.Dispose();
        }

        if (serverFailure is TestFailureException failure) throw failure;
        if (serverFailure != null)
            throw new TestFailureException(
                $"{label}: loopback server failed: {serverFailure.GetType().Name}: {serverFailure.Message}");
        return messages;
    }

    private static bool ExtraByteArrived(NetworkStream stream, int milliseconds)
    {
        try
        {
            stream.ReadTimeout = milliseconds;
            return stream.ReadByte() >= 0;
        }
        catch (IOException)
        {
            // Read timed out: no extra byte.
            return false;
        }
        catch (SocketException)
        {
            return false;
        }
    }
}
