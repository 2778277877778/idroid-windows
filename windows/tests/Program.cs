// SPDX-License-Identifier: GPL-3.0-or-later
using System.Globalization;
using System.Text;

namespace iDroidWin.Tests;

internal static class Program
{
    private static int Main()
    {
        Console.OutputEncoding = Encoding.UTF8;
        DateTimeOffset started = DateTimeOffset.Now;
        string command = Environment.CommandLine;
        var results = TestRunner.Run(TestCatalog.All());

        int passed = results.Count(result => result.Passed);
        int failed = results.Count - passed;

        var report = new StringBuilder();
        report.AppendLine("iDroidWin Windows launcher tests");
        report.AppendLine($"command: {command}");
        report.AppendLine($"working directory: {Environment.CurrentDirectory}");
        report.AppendLine($"date: {started.ToString("O", CultureInfo.InvariantCulture)}");
        report.AppendLine($"utc: {started.UtcDateTime.ToString("O", CultureInfo.InvariantCulture)}");
        report.AppendLine($"host: {Environment.MachineName} ({Environment.OSVersion})");
        report.AppendLine($"runtime: .NET {Environment.Version} ({Environment.ProcessPath})");
        report.AppendLine(new string('-', 78));
        foreach (var result in results) report.AppendLine(result.Line);
        report.AppendLine(new string('-', 78));
        report.AppendLine($"SUMMARY: {passed}/{results.Count} passed, {failed} failed");
        report.AppendLine($"finished: {DateTimeOffset.Now.ToString("O", CultureInfo.InvariantCulture)}");

        string resultsPath = ResultsPath();
        Directory.CreateDirectory(Path.GetDirectoryName(resultsPath)!);
        File.WriteAllText(resultsPath, report.ToString(), new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));

        Console.WriteLine();
        Console.WriteLine(report.ToString().TrimEnd());
        Console.WriteLine();
        Console.WriteLine($"TEST_RESULTS: {resultsPath}");
        return failed == 0 ? 0 : 1;
    }

    /// <summary>
    /// windows/tests/TEST_RESULTS.txt by default.  IDROIDWIN_TEST_RESULTS lets the runner
    /// place it explicitly; otherwise walk up from the binary to the project directory so
    /// both "dotnet run" and an isolated "-o"/--artifacts-path build land in the same spot.
    /// </summary>
    private static string ResultsPath()
    {
        string? overridden = Environment.GetEnvironmentVariable("IDROIDWIN_TEST_RESULTS");
        if (!string.IsNullOrWhiteSpace(overridden)) return Path.GetFullPath(overridden);

        for (var directory = new DirectoryInfo(AppContext.BaseDirectory);
             directory != null;
             directory = directory.Parent)
        {
            if (File.Exists(Path.Combine(directory.FullName, "iDroidWin.Tests.csproj")))
                return Path.Combine(directory.FullName, "TEST_RESULTS.txt");
        }

        return Path.Combine(AppContext.BaseDirectory, "TEST_RESULTS.txt");
    }
}

internal static class TestCatalog
{
    public static IEnumerable<TestCase> All()
    {
        foreach (var test in PanelClientTests.Cases()) yield return test;
        foreach (var test in ConfigTests.Cases()) yield return test;
        foreach (var test in KeyMapTests.Cases()) yield return test;
        foreach (var test in FirmwareStatusTests.Cases()) yield return test;
    }
}
