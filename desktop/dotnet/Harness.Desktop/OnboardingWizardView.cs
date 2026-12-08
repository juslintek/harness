using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Harness.Core;

namespace Harness.Desktop;

public sealed class OnboardingWizardView : StackPanel
{
    readonly Action<string> onConnectOrigin;
    readonly Action onClose;
    string selectedPlatform = OperatingSystem.IsWindows() ? "windows" : "linux";
    string binaryPath = OperatingSystem.IsWindows()
        ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Harness", "bin", "harness.exe")
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "bin", "harness");
    string portText = "4100";
    string statusText = "";
    string errorText = "";
    bool busy;

    public OnboardingWizardView(Action<string> onConnectOrigin, Action onClose)
    {
        this.onConnectOrigin = onConnectOrigin;
        this.onClose = onClose;
        Spacing = 12;
        Render();
    }

    void Render()
    {
        Children.Clear();
        Children.Add(new TextBlock { Text = "Setup wizard", FontSize = 18, FontWeight = FontWeight.SemiBold });
        Children.Add(new TextBlock
        {
            Text = "Install Harness as a background service on this computer, view setup commands for other platforms, or connect to an existing server.",
            Foreground = new SolidColorBrush(Color.Parse("#5b6470")),
            TextWrapping = TextWrapping.Wrap,
        });

        if (statusText.Length > 0)
            Children.Add(new TextBlock { Text = statusText, Foreground = new SolidColorBrush(Color.Parse("#187543")), TextWrapping = TextWrapping.Wrap });
        if (errorText.Length > 0)
            Children.Add(new TextBlock { Text = errorText, Foreground = new SolidColorBrush(Color.Parse("#c0362c")), TextWrapping = TextWrapping.Wrap });

        var tabs = new WrapPanel { Orientation = Orientation.Horizontal };
        foreach (var guide in OnboardingGuides.All)
        {
            var btn = new Button
            {
                Content = guide.Label,
                Margin = new Thickness(0, 0, 6, 6),
                IsEnabled = !busy,
            };
            if (guide.Key == selectedPlatform) btn.Classes.Add("accent");
            var key = guide.Key;
            btn.Click += (_, _) => { selectedPlatform = key; Render(); };
            tabs.Children.Add(btn);
        }
        Children.Add(tabs);

        var active = OnboardingGuides.All.First(g => g.Key == selectedPlatform);
        Children.Add(new TextBlock { Text = active.Summary, TextWrapping = TextWrapping.Wrap });
        Children.Add(new TextBlock { Text = "Install command", FontWeight = FontWeight.Medium });
        Children.Add(new TextBox { Text = active.InstallCommand, IsReadOnly = true });
        Children.Add(new TextBlock { Text = "Service setup command", FontWeight = FontWeight.Medium });
        Children.Add(new TextBox { Text = active.ServiceCommand, IsReadOnly = true });

        if ((OperatingSystem.IsWindows() && active.Key == "windows") ||
            (OperatingSystem.IsLinux() && active.Key == "linux") ||
            (OperatingSystem.IsMacOS() && active.Key == "macos"))
        {
            Children.Add(new TextBlock { Text = "Install local service from this app", FontWeight = FontWeight.SemiBold, Margin = new Thickness(0, 8, 0, 0) });
            var binBox = new TextBox { Text = binaryPath, PlaceholderText = "Path to harness binary", IsEnabled = !busy };
            var portBox = new TextBox { Text = portText, PlaceholderText = "4100", Width = 120, HorizontalAlignment = HorizontalAlignment.Left, IsEnabled = !busy };
            binBox.TextChanged += (_, _) => binaryPath = binBox.Text ?? "";
            portBox.TextChanged += (_, _) => portText = portBox.Text ?? "4100";
            Children.Add(binBox);
            Children.Add(portBox);

            var installBtn = new Button { Content = "Install & start local service", IsEnabled = !busy };
            installBtn.Classes.Add("accent");
            installBtn.Click += async (_, _) =>
            {
                errorText = "";
                statusText = "";
                if (!int.TryParse(portText, out var port) || port is < 1 or > 65535)
                {
                    errorText = "Port must be between 1 and 65535.";
                    Render();
                    return;
                }
                busy = true;
                Render();
                try
                {
                    statusText = await OnboardingGuides.InstallLocalServiceAsync(binaryPath.Trim(), port);
                    onConnectOrigin($"http://localhost:{port}");
                }
                catch (Exception ex)
                {
                    errorText = ex.Message;
                }
                finally
                {
                    busy = false;
                    Render();
                }
            };
            Children.Add(installBtn);
        }

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var connectBtn = new Button { Content = "Connect to an existing server", IsEnabled = !busy };
        connectBtn.Click += (_, _) => onClose();
        actions.Children.Add(connectBtn);
        Children.Add(actions);
    }
}
