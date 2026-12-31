using System.Diagnostics;

namespace Harness.Core;

public sealed record TunnelState(string? Running, string? Origin);

public sealed record CloudflareStatus(bool Enabled, string Name, string? TeamDomain);

public sealed record OidcPublicProvider(string Id, string Name);

public sealed record OnboardingStatus(
    bool Initialized,
    bool HasUsers,
    string InstanceId,
    string Version,
    string Platform,
    string Origin,
    TunnelState Tunnel,
    bool CloudflareAccessEnabled,
    int OidcProviderCount);

public sealed record TargetPlatformGuide(
    string Key,
    string Label,
    string Summary,
    string InstallCommand,
    string ServiceCommand);

public static class OnboardingGuides
{
    public static IReadOnlyList<TargetPlatformGuide> All { get; } =
    [
        new("windows", "Windows (WSL2)",
            "Run both commands inside a WSL2 Linux distribution with systemd enabled.",
            "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
            "~/.local/bin/harness service install --port 4100"),
        new("linux", "Linux Service (systemd)",
            "Runs the full Harness control plane and bubblewrap agent workers as a systemd user unit.",
            "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
            "harness service install --port 4100"),
        new("macos", "macOS Service (launchd)",
            "Runs the full Harness control plane and sandbox-exec agent workers as a LaunchAgent.",
            "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
            "harness service install --port 4100"),
        new("android", "Android APK (Control-Plane Hub)",
            "Hosts the Harness control-plane hub inside an Android Foreground Service.",
            "Download harness-android-debug.apk from https://github.com/juslintek/harness/releases/latest",
            "Open Harness app -> Host server on this Android device"),
        new("ios", "iOS App (Remote Setup + Foreground Hub)",
            "Provisions/connects to a remote server, or runs a foreground-only local hub on iPhone/iPad.",
            "On a Mac, run xcodegen generate in the ios directory. Open Harness.xcodeproj in Xcode, select your signing team and run on your device. The release IPA is unsigned.",
            "Open Harness app -> Onboarding Wizard -> Start Local Hub or Set Up Remote Host"),
    ];

    public static string[] ServiceInstallArguments(int port, string? home = null, string host = "127.0.0.1")
    {
        if (port is < 1 or > 65535) throw new ArgumentOutOfRangeException(nameof(port));
        var args = new List<string> { "service", "install", "--port", port.ToString(), "--host", host };
        if (!string.IsNullOrWhiteSpace(home))
        {
            args.Add("--home");
            args.Add(home);
        }
        return [.. args];
    }

    public static async Task<string> InstallLocalServiceAsync(string binaryPath, int port, string? home = null, CancellationToken ct = default)
    {
        if (!File.Exists(binaryPath))
            throw new FileNotFoundException($"Harness binary not found at {binaryPath}.", binaryPath);
        var info = new ProcessStartInfo(binaryPath)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        foreach (var arg in ServiceInstallArguments(port, home)) info.ArgumentList.Add(arg);
        using var proc = Process.Start(info) ?? throw new InvalidOperationException("Could not start harness service installer.");
        var stdoutTask = proc.StandardOutput.ReadToEndAsync(ct);
        var stderrTask = proc.StandardError.ReadToEndAsync(ct);
        await proc.WaitForExitAsync(ct);
        var stdout = (await stdoutTask).Trim();
        var stderr = (await stderrTask).Trim();
        if (proc.ExitCode != 0)
            throw new InvalidOperationException(string.IsNullOrEmpty(stderr) ? stdout : stderr);
        return string.IsNullOrEmpty(stdout) ? $"Installed Harness service on port {port}." : stdout;
    }
}
