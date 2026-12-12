// SPDX-License-Identifier: GPL-3.0-or-later
using System.Windows.Forms;

namespace iDroidWin.Tests;

/// <summary>
/// PanelSurface.TryMap is the bridge from Windows virtual keys to the HID usages iOS
/// consumes (hostlink.h IDKY).  It is a pure static function, no control is instantiated.
/// </summary>
internal static class KeyMapTests
{
    public static IEnumerable<TestCase> Cases()
    {
        yield return new TestCase("KeyMap_Escape_And_Home", EscapeAndHome);
        yield return new TestCase("KeyMap_VolumeUp_VolumeDown", VolumeKeys);
        yield return new TestCase("KeyMap_Letters", Letters);
        yield return new TestCase("KeyMap_Arrows", Arrows);
    }

    private static string? EscapeAndHome()
    {
        Expect(Keys.Escape, 0x0C, 0x40); // consumer page, iOS Home
        Expect(Keys.Home, 0x07, 0x4A);   // keyboard page, HID Home
        return "Escape -> 0x0C/0x40 (Home), Home -> 0x07/0x4A";
    }

    private static string? VolumeKeys()
    {
        Expect(Keys.VolumeUp, 0x0C, 0xE9);
        Expect(Keys.VolumeDown, 0x0C, 0xEA);
        return "VolumeUp -> 0x0C/0xE9, VolumeDown -> 0x0C/0xEA";
    }

    private static string? Letters()
    {
        Expect(Keys.A, 0x07, 0x04);
        Expect(Keys.M, 0x07, 0x10);
        Expect(Keys.Z, 0x07, 0x1D);
        return "A/M/Z -> 0x07/0x04,0x10,0x1D";
    }

    private static string? Arrows()
    {
        Expect(Keys.Left, 0x07, 0x50);
        Expect(Keys.Right, 0x07, 0x4F);
        Expect(Keys.Up, 0x07, 0x52);
        Expect(Keys.Down, 0x07, 0x51);

        Check.True(!PanelSurface.TryMap(Keys.None, out _, out _), "Keys.None must not map to a HID usage");
        return "Left/Right/Up/Down -> 0x07/0x50,0x4F,0x52,0x51";
    }

    private static void Expect(Keys key, int expectedPage, int expectedUsage)
    {
        bool mapped = PanelSurface.TryMap(key, out int page, out int usage);
        Check.True(mapped, $"{key} should map to a HID usage");
        Check.Equal(expectedPage, page, $"{key} usage page");
        Check.Equal(expectedUsage, usage, $"{key} usage");
    }
}
