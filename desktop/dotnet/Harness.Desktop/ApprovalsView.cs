using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Harness.Core;

namespace Harness.Desktop;

sealed class ApprovalsView : StackPanel, IDisposable
{
    readonly DesktopSession session;
    readonly ApiClient client;
    readonly long generation;
    readonly string? userId;
    readonly Func<Uri, CancellationToken, Task> openBrowser;
    readonly CancellationTokenSource lifetime = new();
    readonly Button refresh = NamedButton("Refresh approvals");
    readonly Button verify = NamedButton("Verify identity in browser");
    readonly Button cancel = NamedButton("Cancel verification");
    readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap };
    readonly StackPanel rows = new() { Spacing = 12 };
    IReadOnlyList<ApprovalSummary> approvals = [];
    CancellationTokenSource? verification;
    bool needsVerification;
    bool busy;
    bool disposed;

    public ApprovalsView(DesktopSession session, ApiClient client, Func<Uri, CancellationToken, Task> openBrowser)
    {
        this.session = session;
        this.client = client;
        this.openBrowser = openBrowser;
        generation = session.Generation;
        userId = session.CurrentUser?.Id;
        Spacing = 8;
        AutomationProperties.SetName(status, "Approvals status");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        Children.Add(new TextBlock { Text = "Guard approvals", FontSize = 18, FontWeight = FontWeight.SemiBold });
        Children.Add(new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 8,
            Children = { refresh, verify, cancel }
        });
        Children.Add(status);
        Children.Add(rows);
        refresh.Click += async (_, _) => await LoadAsync();
        verify.Click += async (_, _) => await RunAsync(VerifyAsync);
        cancel.Click += (_, _) => verification?.Cancel();
        UpdateButtons();
    }

    bool IsCurrent() => !disposed && session.Generation == generation && ReferenceEquals(session.Client, client) &&
        session.Phase == DesktopPhase.Authenticated && userId is not null && session.CurrentUser?.Id == userId;

    void UpdateButtons()
    {
        refresh.IsEnabled = !busy;
        verify.IsVisible = needsVerification;
        verify.IsEnabled = !busy;
        cancel.IsVisible = verification is not null;
        rows.IsEnabled = !busy && !needsVerification;
    }

    public Task LoadAsync() => RunAsync(token => ReadAsync(token));

    async Task RunAsync(Func<CancellationToken, Task> operation)
    {
        if (!IsCurrent() || busy) return;
        var token = lifetime.Token;
        busy = true;
        UpdateButtons();
        try { await operation(token); }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            return;
        }
        catch (ApiException error) when (error.Kind == ApiErrorKind.Unauthorized)
        {
            if (IsCurrent()) session.ExpireIfCurrent(generation, client);
        }
        finally
        {
            busy = false;
            if (IsCurrent()) UpdateButtons();
        }
    }

    async Task ReadAsync(CancellationToken token, string message = "")
    {
        approvals = [];
        rows.Children.Clear();
        status.Text = "Loading approvals…";
        try
        {
            var fresh = await client.ListApprovalsAsync(token);
            if (!IsCurrent()) return;
            approvals = fresh;
            if (message.Length == 0 && needsVerification) message = "Verify your identity before deciding.";
            status.Text = fresh.Count == 0 ? Join(message, "No approvals yet.") : message;
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            AddRows(fresh.Where(a => a.IsWaitingAt(now)).OrderBy(a => a.ExpiresAt), "Waiting", waiting: true);
            AddRows(fresh.Where(a => !a.IsWaitingAt(now)).OrderByDescending(a => a.DecidedAt ?? a.ExpiresAt), "Decided", waiting: false);
        }
        catch (ApiException error) when (error.Kind != ApiErrorKind.Unauthorized)
        {
            if (!IsCurrent()) return;
            if (error.Kind == ApiErrorKind.Forbidden) needsVerification = false;
            status.Text = Join(message, error.Kind == ApiErrorKind.Forbidden
                ? "This account does not have access to approvals."
                : $"Could not load approvals. {error.Message}");
        }
    }

    void AddRows(IEnumerable<ApprovalSummary> approvals, string heading, bool waiting)
    {
        var group = approvals.ToArray();
        if (group.Length == 0) return;
        rows.Children.Add(new TextBlock { Text = heading, FontWeight = FontWeight.SemiBold });
        foreach (var approval in group)
        {
            var expiry = DateTimeOffset.FromUnixTimeMilliseconds(approval.ExpiresAt).ToLocalTime().ToString("g");
            var state = approval.Status == "pending" && !waiting ? "expired" : approval.Status;
            var detail = new StackPanel { Spacing = 4 };
            detail.Children.Add(new SelectableTextBlock { Text = approval.Command, TextWrapping = TextWrapping.Wrap });
            detail.Children.Add(new TextBlock
            {
                Text = $"{state} · Run {approval.RunId} · Approval {approval.Id}",
                TextWrapping = TextWrapping.Wrap
            });
            if (!string.IsNullOrWhiteSpace(approval.Reason))
                detail.Children.Add(new TextBlock { Text = approval.Reason, TextWrapping = TextWrapping.Wrap });
            if (approval.DecidedAt is long decidedAt)
            {
                var decided = DateTimeOffset.FromUnixTimeMilliseconds(decidedAt).ToLocalTime().ToString("g");
                detail.Children.Add(new TextBlock { Text = $"Decided {decided} · {approval.DecidedBy}", TextWrapping = TextWrapping.Wrap });
            }
            else detail.Children.Add(new TextBlock { Text = $"Expires {expiry}" });
            if (waiting)
            {
                var approve = NamedButton("Approve command", $"Approve approval {approval.Id}");
                var deny = NamedButton("Deny", $"Deny approval {approval.Id}");
                approve.Click += async (_, _) => await DecideAsync(approval, approve: true);
                deny.Click += async (_, _) => await DecideAsync(approval, approve: false);
                detail.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { deny, approve } });
            }
            rows.Children.Add(detail);
        }
    }

    Task DecideAsync(ApprovalSummary approval, bool approve)
    {
        if (!IsCurrent() || needsVerification || !approvals.Any(current => ReferenceEquals(current, approval)))
            return Task.CompletedTask;
        if (!approval.IsWaitingAt(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()))
            return RunAsync(token => ReadAsync(token, "This approval has expired."));
        return RunAsync(async token =>
        {
            status.Text = "Sending decision…";
            string message;
            try
            {
                await client.DecideApprovalAsync(approval.Id, approve, token);
                message = approve ? "Approval recorded." : "Denial recorded.";
            }
            catch (ApiException error) when (error.Kind != ApiErrorKind.Unauthorized)
            {
                if (!IsCurrent()) return;
                needsVerification = error.Status == 403 && error.Error == "step_up_required";
                message = error switch
                {
                    { Status: 403, Error: "step_up_required" } => "Verify your identity before deciding.",
                    { Status: 403, Error: "instance_admin_required" } => Join("This request requires an instance administrator.", error.Reason),
                    { Status: 403 } => "This account cannot decide this approval.",
                    { Status: 404 or 409 } => "This approval is no longer available for a decision.",
                    { Kind: ApiErrorKind.Transport or ApiErrorKind.Decoding } => "The server did not confirm the decision.",
                    _ => $"Could not decide this approval. {error.Message}"
                };
            }
            if (IsCurrent()) await ReadAsync(token, message);
        });
    }

    async Task VerifyAsync(CancellationToken token)
    {
        if (!needsVerification) return;
        using var request = CancellationTokenSource.CreateLinkedTokenSource(token);
        verification = request;
        UpdateButtons();
        status.Text = "Continue verification in your browser…";
        string message;
        try
        {
            var verified = await session.BrowserStepUpAsync(openBrowser, request.Token);
            if (!IsCurrent()) return;
            needsVerification = !verified;
            message = verified ? "Identity verified. Choose a decision again." : "Identity verification did not complete.";
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested && !token.IsCancellationRequested)
        {
            message = "Identity verification canceled.";
        }
        finally { verification = null; }
        if (IsCurrent())
        {
            UpdateButtons();
            await ReadAsync(token, message);
        }
    }

    static Button NamedButton(string text, string? name = null)
    {
        var button = new Button { Content = text };
        AutomationProperties.SetName(button, name ?? text);
        return button;
    }

    static string Join(string message, string? detail) =>
        string.IsNullOrEmpty(detail) ? message : string.IsNullOrEmpty(message) ? detail : $"{message} {detail}";

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        lifetime.Cancel();
        lifetime.Dispose();
        approvals = [];
        rows.Children.Clear();
        status.Text = "";
    }
}
