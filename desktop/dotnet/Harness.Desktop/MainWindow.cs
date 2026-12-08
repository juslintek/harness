using System.ComponentModel;
using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Harness.Core;

namespace Harness.Desktop;

public sealed class MainWindow : Window
{
    readonly DesktopSession session = new();
    readonly StackPanel page = new() { Spacing = 14, Margin = new Thickness(28) };
    TextBox? originInput;
    TextBox? emailInput;
    TextBox? codeInput;
    string serverOrigin = "";
    string email = "";
    string notice = "";
    bool showConnection;
    bool showWizard;
    long viewGeneration;
    long actionGeneration;
    CancellationTokenSource? activeAction;
    WorkspaceView? workspaceView;
    TextBlock? errorView;
    TextBlock? accountUserView;
    StackPanel? accountSessionsView;
    ApiClient? workspaceClient;
    long workspaceSessionGeneration = -1;
    string? workspaceUserId;
    bool showWorkspace = true;
    bool sessionTransition;

    public MainWindow()
    {
        Title = "Harness";
        Width = 1180;
        MinWidth = 760;
        Height = 820;
        MinHeight = 560;
        FontFamily = FontFamily.Default;
        Background = new SolidColorBrush(Color.Parse("#f6f7f8"));
        Content = new ScrollViewer { Content = page };
        session.PropertyChanged += SessionChanged;
        Activated += (_, _) => workspaceView?.WindowActivated();
        Closing += (_, _) =>
        {
            InvalidateAction();
            workspaceView?.Dispose();
            workspaceView = null;
            session.Dispose();
        };
        Render();
    }

    void SessionChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (args.PropertyName == nameof(DesktopSession.Generation))
        {
            sessionTransition = true;
            DisposeWorkspace();
            return;
        }
        if (args.PropertyName == nameof(DesktopSession.Phase)) sessionTransition = false;
        if (sessionTransition) return;
        if (args.PropertyName == nameof(DesktopSession.ErrorMessage))
        {
            UpdateError();
            return;
        }
        if (args.PropertyName == nameof(DesktopSession.Sessions))
        {
            UpdateAccountSessions();
            return;
        }
        if (args.PropertyName == nameof(DesktopSession.CurrentUser) && session.Phase == DesktopPhase.Authenticated &&
            workspaceView is not null && session.CurrentUser?.Id == workspaceUserId)
        {
            if (accountUserView is not null)
                accountUserView.Text = $"{session.CurrentUser?.Name} ({session.CurrentUser?.Email})";
            return;
        }
        if (args.PropertyName == nameof(DesktopSession.Phase) || args.PropertyName == nameof(DesktopSession.Origin) ||
            args.PropertyName == nameof(DesktopSession.CurrentUser)) Render();
    }

    void DisposeWorkspace()
    {
        workspaceView?.Deactivate();
        workspaceView?.Dispose();
        workspaceView = null;
        workspaceClient = null;
        workspaceUserId = null;
        workspaceSessionGeneration = -1;
    }

    void Render()
    {
        SaveCurrentForm();
        originInput = null;
        emailInput = null;
        codeInput = null;
        viewGeneration++;
        page.Children.Clear();
        errorView = null;
        accountUserView = null;
        accountSessionsView = null;
        page.Children.Add(new TextBlock { Text = "Harness", FontSize = 24, FontWeight = FontWeight.SemiBold });
        page.Children.Add(new TextBlock
        {
            Text = "Connect to a Harness server to supervise your workspace.",
            Foreground = Brush("#5b6470"),
            TextWrapping = TextWrapping.Wrap
        });

        if (session.ErrorMessage is { Length: > 0 } error)
        {
            errorView = ErrorText(error);
            page.Children.Add(errorView);
        }
        if (notice.Length > 0)
            page.Children.Add(new TextBlock { Text = notice, Foreground = Brush("#187543"), TextWrapping = TextWrapping.Wrap });

        if (showWizard)
            RenderWizard();
        else if (session.Phase is DesktopPhase.Connecting or DesktopPhase.Disconnected || showConnection)
            RenderConnection();
        else if (session.Phase == DesktopPhase.Authenticated)
            RenderAuthenticated();
        else
            RenderSignIn();
    }

    void RenderAuthenticated()
    {
        var navigation = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        navigation.Children.Add(Button("Workspace", () => { showWorkspace = true; Render(); }, enabled: true));
        navigation.Children.Add(Button("Account", () => { showWorkspace = false; Render(); }, enabled: true));
        page.Children.Add(navigation);
        if (!showWorkspace)
        {
            if (workspaceView is not null) workspaceView.Deactivate();
            RenderAccount();
            return;
        }
        navigation.Children.Add(Button("Sign out", SignOut, enabled: !IsBusy));
        navigation.Children.Add(Button("Change server", SwitchServer, availableWhileBusy: true));
        EnsureWorkspace();
        if (workspaceView is not null)
        {
            page.Children.Add(workspaceView);
            workspaceView.Activate();
        }
    }

    void EnsureWorkspace()
    {
        var currentClient = session.Client;
        var currentUser = session.CurrentUser?.Id;
        if (currentClient is null || currentUser is null) return;
        if (workspaceView is not null && workspaceSessionGeneration == session.Generation &&
            ReferenceEquals(workspaceClient, currentClient) && workspaceUserId == currentUser) return;
        workspaceView?.Dispose();
        workspaceView = new WorkspaceView(session);
        workspaceSessionGeneration = session.Generation;
        workspaceClient = currentClient;
        workspaceUserId = currentUser;
    }

    void SaveCurrentForm()
    {
        if (originInput is not null) serverOrigin = originInput.Text ?? "";
        if (emailInput is not null) email = emailInput.Text ?? "";
    }

    void RenderConnection()
    {
        page.Children.Add(Heading("Connect to your server"));
        page.Children.Add(Label("Server address"));
        originInput = Named(new TextBox { Text = serverOrigin, PlaceholderText = "https://harness.example.com", IsEnabled = !IsBusy }, "Server address");
        page.Children.Add(originInput);
        if (session.Phase == DesktopPhase.Connecting)
        {
            page.Children.Add(Status("Connecting…"));
            page.Children.Add(Button("Cancel", () => activeAction?.Cancel(), availableWhileBusy: true));
        }
        else
        {
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            actions.Children.Add(Button("Connect", () =>
            {
                var targetOrigin = originInput.Text ?? "";
                ClearCredentials();
                serverOrigin = targetOrigin;
                showConnection = false;
                Run(async (actionId, token) =>
                {
                    var operation = session.ConnectAsync(targetOrigin, token);
                    var expectedGeneration = session.Generation;
                    var expectedClient = session.Client;
                    await operation;
                    if (!IsCurrent(actionId, expectedGeneration, expectedClient)) return;
                    if (session.Phase == DesktopPhase.Disconnected) showConnection = true;
                    notice = "";
                    Render();
                });
            }, primary: true));
            actions.Children.Add(Button("Setup wizard", () => { showWizard = true; Render(); }, availableWhileBusy: true));
            page.Children.Add(actions);
        }
        page.Children.Add(new TextBlock
        {
            Text = "Remote servers need HTTPS. HTTP works only on this computer (localhost or a loopback address).",
            Foreground = Brush("#5b6470"),
            TextWrapping = TextWrapping.Wrap
        });
    }

    void RenderWizard()
    {
        page.Children.Add(new OnboardingWizardView(
            origin =>
            {
                serverOrigin = origin;
                showWizard = false;
                showConnection = true;
                Render();
            },
            () =>
            {
                showWizard = false;
                showConnection = true;
                Render();
            }));
    }

    CloudflareStatus? cfStatus;
    IReadOnlyList<OidcPublicProvider> oidcProviders = [];
    string? ssoOriginLoaded;

    void LoadSsoOptions(string origin, ApiClient client)
    {
        if (ssoOriginLoaded == origin) return;
        ssoOriginLoaded = origin;
        var ui = SynchronizationContext.Current;
        _ = Task.Run(async () =>
        {
            CloudflareStatus? cf = null;
            IReadOnlyList<OidcPublicProvider> oidc = [];
            try { cf = await client.CloudflareStatusAsync(); } catch { }
            try { oidc = await client.OidcPublicProvidersAsync(); } catch { }
            void Apply()
            {
                if (ssoOriginLoaded != origin) return;
                cfStatus = cf;
                oidcProviders = oidc;
                Render();
            }
            if (ui is not null) ui.Post(_ => Apply(), null);
        });
    }

    void OpenBrowserUrl(string url)
    {
        try
        {
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            notice = ex.Message;
            Render();
        }
    }

    void RenderSignIn()
    {
        if (session.Origin is { } currentOrigin && session.Client is { } activeClient)
            LoadSsoOptions(currentOrigin, activeClient);
        page.Children.Add(Heading("Sign in"));
        var connectedServer = new TextBlock { Text = $"Connected server: {session.Origin}", TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetName(connectedServer, "Connected server");
        page.Children.Add(connectedServer);
        page.Children.Add(Label("Email"));
        emailInput = Named(new TextBox { Text = email, PlaceholderText = "you@example.com", IsEnabled = !IsBusy }, "Email address");
        page.Children.Add(emailInput);
        page.Children.Add(Button("Request email code", () =>
        {
            var requestedEmail = emailInput.Text ?? "";
            email = requestedEmail;
            notice = "";
            Run(async (actionId, token) =>
            {
                var expectedGeneration = session.Generation;
                var expectedClient = session.Client;
                var operation = session.RequestCodeAsync(requestedEmail, token);
                await operation;
                if (!IsCurrent(actionId, expectedGeneration, expectedClient)) return;
                notice = "If this email is eligible, a code has been requested. Delivery depends on the server’s email setup.";
                Render();
            });
        }, enabled: !IsBusy, primary: true));
        page.Children.Add(Label("Verification code"));
        codeInput = Named(new TextBox { PlaceholderText = "Enter the code", PasswordChar = '•', IsEnabled = !IsBusy }, "Verification code");
        page.Children.Add(codeInput);
        page.Children.Add(Button("Verify and sign in", () =>
        {
            var requestedEmail = emailInput.Text ?? "";
            var requestedCode = codeInput.Text ?? "";
            email = requestedEmail;
            codeInput = null;
            notice = "";
            Run(async (actionId, token) =>
            {
                var expectedGeneration = session.Generation;
                var expectedClient = session.Client;
                var operation = session.VerifyAsync(requestedEmail, requestedCode, token);
                await operation;
                if (!IsCurrent(actionId, expectedGeneration, expectedClient)) return;
                notice = "";
                Render();
            });
        }, enabled: !IsBusy, primary: true));
        if (session.Origin is { } originBase && (cfStatus?.Enabled == true || oidcProviders.Count > 0))
        {
            if (cfStatus is { Enabled: true } cf)
            {
                var label = cf.Name == "Cloudflare Access" ? "Sign in with Cloudflare" : $"Sign in with {cf.Name}";
                page.Children.Add(Button(label, () => OpenBrowserUrl($"{originBase}/api/auth/cloudflare/start"), enabled: !IsBusy));
            }
            foreach (var provider in oidcProviders)
            {
                var p = provider;
                page.Children.Add(Button($"Sign in with {p.Name}", () => OpenBrowserUrl($"{originBase}/api/auth/oidc/{Uri.EscapeDataString(p.Id)}/start"), enabled: !IsBusy));
            }
        }
        else if (session.Origin is { } fallbackOrigin)
        {
            page.Children.Add(Button("Sign in in browser (Cloudflare / Passkey)", () => OpenBrowserUrl($"{fallbackOrigin}/#/login"), enabled: !IsBusy));
        }
        page.Children.Add(Button("Change server", SwitchServer, enabled: !session.SignOutPending, availableWhileBusy: !session.SignOutPending));
        if (IsBusy && !session.SignOutPending)
        {
            page.Children.Add(Status("Signing in…"));
            page.Children.Add(Button("Cancel", () => activeAction?.Cancel(), availableWhileBusy: true));
        }
        else if (session.SignOutPending)
            page.Children.Add(Status("Signing out…"));
    }

    void RenderAccount()
    {
        var user = session.CurrentUser;
        page.Children.Add(Heading("Account"));
        page.Children.Add(new TextBlock { Text = $"Connected server: {session.Origin}", TextWrapping = TextWrapping.Wrap });
        accountUserView = new TextBlock { Text = $"{user?.Name} ({user?.Email})", FontSize = 16, FontWeight = FontWeight.Medium };
        page.Children.Add(accountUserView);
        page.Children.Add(Status(user?.InstanceAdmin == true ? "Instance administrator" : "Member"));
        page.Children.Add(Heading("Sessions"));
        accountSessionsView = new StackPanel { Spacing = 4 };
        page.Children.Add(accountSessionsView);
        UpdateAccountSessions();
        page.Children.Add(Button("Sign out", SignOut, enabled: !IsBusy));
        page.Children.Add(Button("Change server", SwitchServer, availableWhileBusy: true));
        if (IsBusy)
        {
            page.Children.Add(Status("Signing out…"));
            page.Children.Add(Button("Cancel", () => activeAction?.Cancel(), availableWhileBusy: true));
        }
    }

    void UpdateError()
    {
        var error = session.ErrorMessage;
        if (string.IsNullOrEmpty(error))
        {
            if (errorView is not null) page.Children.Remove(errorView);
            errorView = null;
            return;
        }
        if (errorView is null)
        {
            errorView = ErrorText(error);
            var headerEnd = Math.Min(2, page.Children.Count);
            page.Children.Insert(headerEnd, errorView);
        }
        else errorView.Text = error;
    }

    void UpdateAccountSessions()
    {
        if (accountSessionsView is null) return;
        accountSessionsView.Children.Clear();
        if (session.Sessions.Count == 0)
            accountSessionsView.Children.Add(Status("No active sessions"));
        else
            foreach (var activeSession in session.Sessions)
                accountSessionsView.Children.Add(Status($"{activeSession.Method} · {(activeSession.Current ? "Current session" : "Other session")}"));
    }

    static TextBlock ErrorText(string error)
    {
        var text = new TextBlock { Text = error, Foreground = Brush("#c0362c"), TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetName(text, "Error");
        return text;
    }

    void SignOut()
    {
        showWorkspace = false;
        ClearCredentials();
        Run(async (actionId, token) =>
        {
            var operation = session.SignOutAsync(token);
            var expectedGeneration = session.Generation;
            var expectedClient = session.Client;
            await operation;
            if (IsCurrent(actionId, expectedGeneration, expectedClient)) Render();
        });
    }

    void SwitchServer()
    {
        var previousOrigin = session.Origin ?? serverOrigin;
        InvalidateAction();
        ClearCredentials();
        serverOrigin = previousOrigin;
        showConnection = true;
        session.Disconnect();
        Render();
    }

    void ClearCredentials()
    {
        emailInput = null;
        codeInput = null;
        email = "";
        notice = "";
    }

    void Run(Func<long, CancellationToken, Task> action)
    {
        InvalidateAction();
        var actionId = ++actionGeneration;
        activeAction = new CancellationTokenSource();
        Render();
        _ = RunAsync(action, actionId, activeAction);
    }

    void InvalidateAction()
    {
        actionGeneration++;
        var previousAction = activeAction;
        activeAction = null;
        previousAction?.Cancel();
    }

    async Task RunAsync(Func<long, CancellationToken, Task> action, long actionId, CancellationTokenSource cancellation)
    {
        try { await action(actionId, cancellation.Token); }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
            if (IsCurrentAction(actionId)) notice = "Request canceled.";
        }
        catch (Exception error)
        {
            if (IsCurrentAction(actionId) && session.ErrorMessage != error.Message) notice = error.Message;
        }
        finally
        {
            if (ReferenceEquals(activeAction, cancellation))
            {
                activeAction = null;
                cancellation.Dispose();
                Render();
            }
            else cancellation.Dispose();
        }
    }

    bool IsCurrent(long actionId, long expectedGeneration, Harness.Core.ApiClient? expectedClient) =>
        IsCurrentAction(actionId) && session.Generation == expectedGeneration && ReferenceEquals(session.Client, expectedClient);

    bool IsCurrentAction(long actionId) => activeAction is not null && actionGeneration == actionId;

    bool IsBusy => activeAction is not null;

    Button Button(string text, Action action, bool enabled = true, bool availableWhileBusy = false, bool primary = false)
    {
        var renderedView = viewGeneration;
        var button = new Button
        {
            Content = text,
            HorizontalAlignment = HorizontalAlignment.Left,
            MinWidth = 120,
            IsEnabled = availableWhileBusy || enabled && !IsBusy
        };
        if (primary) button.Classes.Add("accent");
        AutomationProperties.SetName(button, text);
        button.Click += (_, _) =>
        {
            if (renderedView == viewGeneration && button.IsEnabled) action();
        };
        return button;
    }

    static TextBox Named(TextBox input, string name)
    {
        AutomationProperties.SetName(input, name);
        return input;
    }

    static TextBlock Heading(string text) => new() { Text = text, FontSize = 18, FontWeight = FontWeight.SemiBold, Margin = new Thickness(0, 10, 0, 0) };
    static TextBlock Label(string text) => new() { Text = text, FontWeight = FontWeight.Medium };
    static TextBlock Status(string text) => new() { Text = text, Foreground = Brush("#5b6470") };
    static SolidColorBrush Brush(string color) => new(Color.Parse(color));
}
