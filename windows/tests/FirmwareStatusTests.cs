// SPDX-License-Identifier: GPL-3.0-or-later
namespace iDroidWin.Tests;

/// <summary>
/// FirmwareDownloader.Status is a pure file-system probe.  These tests never call the
/// downloader: the real IPSW members total ~11 GB and require the network.
/// </summary>
internal static class FirmwareStatusTests
{
    public static IEnumerable<TestCase> Cases()
    {
        yield return new TestCase("Firmware_Status_Missing_Short_Full", StatusMissingShortFull);
    }

    private static string? StatusMissingShortFull()
    {
        using var temp = new TempDirectory("firmware");
        var member = FirmwareDownloader.PhoneMembers[0]; // DeviceTree.d27ap.im4p, 51,588 bytes

        var missing = FirmwareDownloader.Status(temp.Path, member);
        Check.False(missing.present, "missing member must not be reported present");
        Check.Equal(0L, missing.size, "missing member size");
        Check.Equal(0, Directory.GetFiles(temp.Path).Length, "Status must not create files for a missing member");

        string path = temp.File(member.Name);
        File.WriteAllBytes(path, new byte[1000]);
        var shortFile = FirmwareDownloader.Status(temp.Path, member);
        Check.True(shortFile.present, "short member must be reported present");
        Check.Equal(1000L, shortFile.size, "short member actual size");
        Check.True(shortFile.size < member.Size, "short member is smaller than the expected size");

        File.WriteAllBytes(path, new byte[(int)member.Size]);
        var full = FirmwareDownloader.Status(temp.Path, member);
        Check.True(full.present, "full member must be reported present");
        Check.Equal(member.Size, full.size, "full member size");

        Check.Equal(1, Directory.GetFiles(temp.Path).Length, "Status must not create .part or other files");
        Check.False(File.Exists(path + ".part"), "Status must not create a .part file");

        return $"missing=(false,0), short=(true,1000), full=(true,{member.Size}); no download attempted";
    }
}
