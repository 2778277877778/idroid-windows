// SPDX-License-Identifier: GPL-3.0-or-later
using System.Net;
using System.Net.Http.Headers;

namespace iDroidWin;

/// <summary>
/// Downloads the three IPSW members iDroid needs, with HTTP Range resume, mirroring
/// docker/fetch-firmware.py. Firmware is Apple's; the user is responsible for its license.
/// </summary>
public sealed class FirmwareDownloader
{
    public const string IpswUrl =
        "https://updates.cdn-apple.com/2026FallFCS/c88fcdd7-5c0b-4f57-81f3-42fc081327fc/iPhone14,7_27.2.1_24B156_Restore.ipsw";

    public sealed record Member(string Name, string IpswPath, long Size);

    public static readonly Member[] PhoneMembers =
    {
        new("DeviceTree.d27ap.im4p", "Firmware/all_flash/DeviceTree.d27ap.im4p", 51_588),
        new("141-09773-235.dmg.aea", "141-09773-235.dmg.aea", 2_415_919_104),
        new("141-10327-223.dmg.aea", "141-10327-223.dmg.aea", 8_388_608_000),
    };

    private static readonly HttpClient Http = new(new HttpClientHandler
    {
        AutomaticDecompression = DecompressionMethods.None,
        AllowAutoRedirect = true,
    })
    {
        Timeout = Timeout.InfiniteTimeSpan,
    };

    public event Action<string, long, long>? Progress; // name, done, total
    public event Action<string>? Note;

    public static (bool present, long size) Status(string dir, Member m)
    {
        var path = Path.Combine(dir, m.Name);
        if (!File.Exists(path)) return (false, 0);
        return (true, new FileInfo(path).Length);
    }

    public async Task DownloadAllAsync(string dir, CancellationToken ct)
    {
        Directory.CreateDirectory(dir);
        foreach (var m in PhoneMembers)
        {
            ct.ThrowIfCancellationRequested();
            await DownloadMemberAsync(dir, m, ct).ConfigureAwait(false);
        }
    }

    public async Task DownloadMemberAsync(string dir, Member m, CancellationToken ct)
    {
        var final = Path.Combine(dir, m.Name);
        var part = final + ".part";
        long have = File.Exists(part) ? new FileInfo(part).Length : 0;
        if (have == m.Size)
        {
            File.Move(part, final, overwrite: true);
            Note?.Invoke($"{m.Name}: already complete");
            return;
        }
        if (have > m.Size)
        {
            File.Delete(part);
            have = 0;
        }

        using var req = new HttpRequestMessage(HttpMethod.Get, IpswUrl);
        if (have > 0) req.Headers.Range = new RangeHeaderValue(have, null);
        using var resp = await Http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        if (resp.StatusCode != HttpStatusCode.PartialContent && resp.StatusCode != HttpStatusCode.OK)
            throw new HttpRequestException($"HTTP {(int)resp.StatusCode} for {m.Name}");
        if (resp.StatusCode == HttpStatusCode.OK && have > 0)
        {
            // The CDN ignored Range: start over rather than corrupt the file.
            File.Delete(part);
            have = 0;
        }
        long? contentLength = resp.Content.Headers.ContentLength;
        long total = m.Size;
        Note?.Invoke($"{m.Name}: {(have == 0 ? "downloading" : $"resuming at {have:N0}")} ({total:N0} bytes)");
        await using var src = await resp.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        await using var dst = new FileStream(part, FileMode.Append, FileAccess.Write, FileShare.None, 1 << 20, useAsync: true);
        var buffer = new byte[1 << 20];
        long done = have;
        var last = DateTime.UtcNow;
        while (true)
        {
            int n = await src.ReadAsync(buffer, ct).ConfigureAwait(false);
            if (n <= 0) break;
            await dst.WriteAsync(buffer.AsMemory(0, n), ct).ConfigureAwait(false);
            done += n;
            if ((DateTime.UtcNow - last).TotalMilliseconds >= 250)
            {
                Progress?.Invoke(m.Name, done, total);
                last = DateTime.UtcNow;
            }
        }
        await dst.FlushAsync(ct).ConfigureAwait(false);
        dst.Close();
        if (done != total)
            throw new IOException($"{m.Name}: got {done:N0} bytes, expected {total:N0}");
        File.Move(part, final, overwrite: true);
        Progress?.Invoke(m.Name, done, total);
        Note?.Invoke($"{m.Name}: complete");
    }
}
