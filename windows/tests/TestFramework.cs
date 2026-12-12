// SPDX-License-Identifier: GPL-3.0-or-later
using System.Diagnostics;
using System.Globalization;

namespace iDroidWin.Tests;

/// <summary>A test assertion failed; the message is reported as the test's failure.</summary>
internal sealed class TestFailureException : Exception
{
    public TestFailureException(string message) : base(message)
    {
    }
}

/// <summary>One test: returns an optional detail shown on success, throws on failure.</summary>
internal sealed record TestCase(string Name, Func<string?> Body);

internal sealed record TestResult(string Name, bool Passed, string Message, TimeSpan Duration)
{
    public string Line =>
        $"[{(Passed ? "PASS" : "FAIL")}] {Name} ({Duration.TotalMilliseconds.ToString("F0", CultureInfo.InvariantCulture)} ms): {Message}";
}

internal static class TestRunner
{
    public static IReadOnlyList<TestResult> Run(IEnumerable<TestCase> cases)
    {
        var results = new List<TestResult>();
        foreach (var test in cases)
        {
            var stopwatch = Stopwatch.StartNew();
            string message;
            bool passed;
            try
            {
                var detail = test.Body();
                passed = true;
                message = string.IsNullOrWhiteSpace(detail) ? "ok" : detail;
            }
            catch (TestFailureException ex)
            {
                passed = false;
                message = ex.Message;
            }
            catch (Exception ex)
            {
                passed = false;
                message = $"{ex.GetType().Name}: {ex.Message}";
            }
            stopwatch.Stop();
            var result = new TestResult(test.Name, passed, message, stopwatch.Elapsed);
            results.Add(result);
            // Print as we go so a hang is visible in the console log.
            Console.WriteLine(result.Line);
        }
        return results;
    }
}

internal static class Check
{
    public static void True(bool condition, string what)
    {
        if (!condition) throw new TestFailureException(what);
    }

    public static void False(bool condition, string what) => True(!condition, what);

    public static void Equal<T>(T expected, T actual, string what)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
            throw new TestFailureException($"{what}: expected {Describe(expected)}, got {Describe(actual)}");
    }

    public static void Bytes(ReadOnlySpan<byte> expected, ReadOnlySpan<byte> actual, string what)
    {
        if (expected.Length != actual.Length || !expected.SequenceEqual(actual))
            throw new TestFailureException(
                $"{what}: expected [{Hex(expected)}] ({expected.Length} bytes), got [{Hex(actual)}] ({actual.Length} bytes)");
    }

    public static void Close(float expected, float actual, float tolerance, string what)
    {
        if (float.IsNaN(actual) || Math.Abs(expected - actual) > tolerance)
            throw new TestFailureException(
                $"{what}: expected {expected.ToString("R", CultureInfo.InvariantCulture)} +/- {tolerance.ToString("R", CultureInfo.InvariantCulture)}, got {actual.ToString("R", CultureInfo.InvariantCulture)}");
    }

    public static void Contains(string actual, string expectedSubstring, string what)
    {
        if (!actual.Contains(expectedSubstring, StringComparison.Ordinal))
            throw new TestFailureException($"{what}: {Describe(actual)} does not contain {Describe(expectedSubstring)}");
    }

    public static string Hex(ReadOnlySpan<byte> bytes) =>
        string.Join(' ', bytes.ToArray().Select(b => b.ToString("X2", CultureInfo.InvariantCulture)));

    private static string Describe<T>(T value) => value switch
    {
        null => "null",
        string s => $"\"{s}\"",
        IFormattable formattable => formattable.ToString(null, CultureInfo.InvariantCulture) ?? string.Empty,
        _ => value.ToString() ?? string.Empty,
    };
}

internal static class TestWait
{
    public static void Until(Func<bool> condition, TimeSpan timeout, string failure)
    {
        var stopwatch = Stopwatch.StartNew();
        while (!condition())
        {
            if (stopwatch.Elapsed > timeout) throw new TestFailureException(failure);
            Thread.Sleep(5);
        }
    }
}

/// <summary>A unique temporary directory, removed on dispose (best effort).</summary>
internal sealed class TempDirectory : IDisposable
{
    // Some agent sandboxes deny writes below %TEMP% while allowing the workspace, so probe
    // the OS temp dir once and fall back to a directory beside the test binaries.
    private static readonly Lazy<string> Root = new(CreateRoot, LazyThreadSafetyMode.ExecutionAndPublication);

    public string Path { get; }

    public TempDirectory(string label)
    {
        Path = System.IO.Path.Combine(Root.Value, $"{label}-{Guid.NewGuid():N}");
        Directory.CreateDirectory(Path);
    }

    private static string CreateRoot()
    {
        string? overridden = Environment.GetEnvironmentVariable("IDROIDWIN_TEST_TEMP");
        if (!string.IsNullOrWhiteSpace(overridden)) return CreateWritableRoot(System.IO.Path.GetFullPath(overridden));

        try
        {
            string temp = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "iDroidWin.Tests");
            return CreateWritableRoot(temp);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return CreateWritableRoot(System.IO.Path.Combine(AppContext.BaseDirectory, "test-temp"));
        }
    }

    private static string CreateWritableRoot(string directory)
    {
        Directory.CreateDirectory(directory);
        string probe = System.IO.Path.Combine(directory, $".write-probe-{Guid.NewGuid():N}");
        System.IO.File.WriteAllText(probe, "probe");
        System.IO.File.Delete(probe);
        return directory;
    }

    public string File(string name) => System.IO.Path.Combine(Path, name);

    public void Dispose()
    {
        try
        {
            Directory.Delete(Path, recursive: true);
        }
        catch
        {
            // Temp cleanup must never turn a passing test into a failure.
        }
    }
}
