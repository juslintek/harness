using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Controls.Templates;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.VisualTree;
using Harness.Core;

namespace Harness.Desktop;

sealed class RunsView : StackPanel, IDisposable
{
    readonly DesktopSession session;
    readonly ApiClient client;
    readonly long generation;
    readonly string? userId;
    readonly Func<Uri, CancellationToken, Task> openBrowser;
    readonly Action<RunsView> accessLost;
    readonly CancellationTokenSource lifetime = new();
    readonly Button refresh = NamedButton("Refresh runs");
    readonly Button newRun = NamedButton("New run");
    readonly Button startRun = NamedButton("Start run");
    readonly Button discardDraft = NamedButton("Discard run draft");
    readonly Button refreshAgents = NamedButton("Refresh run agents");
    readonly Button verifyStart = NamedButton("Verify run creation in browser");
    readonly Button cancelStartVerification = NamedButton("Cancel run creation verification");
    readonly Button cancelRun = NamedButton("Cancel run");
    readonly Button verify = NamedButton("Verify identity in browser");
    readonly Button cancelVerification = NamedButton("Cancel verification");
    readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap };
    readonly TextBlock creationStatus = new() { TextWrapping = TextWrapping.Wrap };
    readonly TextBlock agentStatus = new() { TextWrapping = TextWrapping.Wrap };
    readonly StackPanel creation = new() { Spacing = 6, IsVisible = false };
    readonly ComboBox agent = new() { PlaceholderText = "Choose an agent" };
    readonly TextBox repo = new() { MaxLength = 4096, PlaceholderText = "/absolute/path/to/repo" };
    readonly AutoCompleteBox model = new() { MaxLength = 200, PlaceholderText = "Agent default" };
    readonly TextBox prompt = new()
    {
        AcceptsReturn = true, MinHeight = 75, MaxHeight = 150, MaxLength = 20000, TextWrapping = TextWrapping.Wrap
    };
    readonly StackPanel rows = new() { Spacing = 8 };
    readonly StackPanel details = new() { Spacing = 6 };
    readonly HashSet<string> cancellationRequested = new(StringComparer.Ordinal);
    IReadOnlyList<RunSummary> runs = [];
    string? selectedId;
    string? verificationRunId;
    RunDetail? currentDetail;
    CancellationTokenSource? verification;
    bool canReadRuns;
    bool detailFresh;
    bool startNeedsVerification;
    bool verifyingStart;
    bool busy;
    bool disposed;

    public RunsView(DesktopSession session, ApiClient client, Func<Uri, CancellationToken, Task> openBrowser,
        Action<RunsView> accessLost)
    {
        this.session = session;
        this.client = client;
        this.openBrowser = openBrowser;
        this.accessLost = accessLost;
        generation = session.Generation;
        userId = session.CurrentUser?.Id;
        Spacing = 8;
        AutomationProperties.SetName(status, "Runs status");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetName(creationStatus, "Run creation status");
        AutomationProperties.SetLiveSetting(creationStatus, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(agentStatus, AutomationLiveSetting.Polite);
        AutomationProperties.SetName(details, "Run detail");
        agent.ItemTemplate = new FuncDataTemplate<RunAgent>((option, _) => new TextBlock { Text = option?.Name });
        agent.SelectionChanged += (_, _) =>
        {
            model.ItemsSource = (agent.SelectedItem as RunAgent)?.Models.Select(option => option.Id).ToArray();
            UpdateButtons();
        };
        creation.Children.Add(new TextBlock { Text = "Start a run", FontWeight = FontWeight.SemiBold });
        creation.Children.Add(Field("Agent", agent));
        creation.Children.Add(agentStatus);
        creation.Children.Add(Field("Repository path on server", repo));
        creation.Children.Add(Field("Model (optional)", model));
        creation.Children.Add(Field("Prompt", prompt));
        creation.Children.Add(creationStatus);
        creation.Children.Add(new WrapPanel
        {
            ItemSpacing = 8, LineSpacing = 6,
            Children = { startRun, verifyStart, cancelStartVerification, refreshAgents, discardDraft }
        });
        Children.Add(new TextBlock { Text = "Recent runs", FontSize = 18, FontWeight = FontWeight.SemiBold });
        Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { refresh, newRun } });
        Children.Add(creation);
        Children.Add(new ScrollViewer { Content = rows, MaxHeight = 210 });
        Children.Add(status);
        Children.Add(new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 8,
            Children = { cancelRun, verify, cancelVerification }
        });
        Children.Add(details);
        refresh.Click += async (_, _) => await LoadAsync();
        newRun.Click += async (_, _) =>
        {
            await RunAsync(OpenCreationAsync);
            if (CanInteract() && creation.IsVisible) agent.Focus();
        };
        refreshAgents.Click += async (_, _) => await RunAsync(ReadAgentsAsync);
        startRun.Click += async (_, _) => await RunAsync(StartRunAsync);
        discardDraft.Click += (_, _) =>
        {
            if (CanInteract() && !busy) ClearCreation();
        };
        verifyStart.Click += async (_, _) => await RunAsync(token => VerifyAsync(token, forStart: true));
        cancelStartVerification.Click += (_, _) =>
        {
            if (CanInteract() && verifyingStart) verification?.Cancel();
        };
        cancelRun.Click += async (_, _) => await RunAsync(CancelRunAsync);
        verify.Click += async (_, _) => await RunAsync(token => VerifyAsync(token, forStart: false));
        cancelVerification.Click += (_, _) =>
        {
            if (CanInteract() && !verifyingStart) verification?.Cancel();
        };
        UpdateButtons();
    }

    public bool IsCurrent() => !disposed && session.Generation == generation && ReferenceEquals(session.Client, client) &&
        session.Phase == DesktopPhase.Authenticated && userId is not null &&
        session.CurrentUser is { InstanceAdmin: true } user && user.Id == userId;

    bool CanInteract() => IsCurrent() && this.IsAttachedToVisualTree();

    void UpdateButtons()
    {
        refresh.IsEnabled = !busy;
        rows.IsEnabled = !busy;
        newRun.IsEnabled = !busy && canReadRuns && !creation.IsVisible;
        agent.IsEnabled = repo.IsEnabled = prompt.IsEnabled = model.IsEnabled = !busy;
        startRun.IsEnabled = !busy && canReadRuns && creation.IsVisible && agent.SelectedItem is RunAgent &&
            !startNeedsVerification;
        discardDraft.IsEnabled = refreshAgents.IsEnabled = !busy;
        verifyStart.IsVisible = startNeedsVerification;
        verifyStart.IsEnabled = !busy;
        cancelStartVerification.IsVisible = verification is not null && verifyingStart;
        cancelRun.IsVisible = currentDetail?.Run.IsActive == true;
        cancelRun.IsEnabled = !busy && detailFresh && selectedId is not null && verificationRunId != selectedId &&
            !cancellationRequested.Contains(selectedId);
        verify.IsVisible = detailFresh && selectedId is not null && verificationRunId == selectedId;
        verify.IsEnabled = !busy;
        cancelVerification.IsVisible = verification is not null && !verifyingStart;
    }

    public Task LoadAsync() => RunAsync(token => ReadRunsAsync(token));

    async Task RunAsync(Func<CancellationToken, Task> operation)
    {
        if (!CanInteract() || busy) return;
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
        catch (ApiException error) when (error.Kind == ApiErrorKind.Forbidden)
        {
            if (IsCurrent()) accessLost(this);
        }
        finally
        {
            busy = false;
            if (IsCurrent()) UpdateButtons();
        }
    }

    async Task ReadRunsAsync(CancellationToken token, string message = "", string? createdId = null)
    {
        detailFresh = false;
        status.Text = Join(message, "Loading runs…");
        IReadOnlyList<RunSummary> fresh;
        try
        {
            fresh = await client.ListRunsAsync(token);
        }
        catch (ApiException error) when (error.Kind is not (ApiErrorKind.Unauthorized or ApiErrorKind.Forbidden))
        {
            if (!IsCurrent()) return;
            var failure = Join(message, $"Could not load runs. {error.Message}");
            if (createdId is null) status.Text = Join(failure, canReadRuns ? "Showing the last loaded runs." : "");
            else await ReadDetailAsync(createdId, token, failure);
            return;
        }
        if (!IsCurrent()) return;

        canReadRuns = true;
        runs = fresh;
        rows.Children.Clear();
        cancellationRequested.ExceptWith(fresh.Where(run => !run.IsActive).Select(run => run.Id));
        if (verificationRunId is { } pending && fresh.Any(run => run.Id == pending && !run.IsActive))
            verificationRunId = null;
        foreach (var run in fresh)
        {
            var row = NamedButton($"View run {run.Id}");
            row.HorizontalAlignment = HorizontalAlignment.Stretch;
            row.Content = new TextBlock { Text = Text(run), TextWrapping = TextWrapping.Wrap };
            row.Click += async (_, _) => await SelectAsync(run);
            rows.Children.Add(row);
        }
        if (selectedId is { } id) await ReadDetailAsync(id, token, message);
        else status.Text = Join(message, fresh.Count == 0 ? "No runs yet." : "");
    }

    async Task OpenCreationAsync(CancellationToken token)
    {
        if (!canReadRuns || creation.IsVisible) return;
        creation.IsVisible = true;
        await ReadAgentsAsync(token);
    }

    async Task ReadAgentsAsync(CancellationToken token)
    {
        if (!creation.IsVisible) return;
        var previousId = (agent.SelectedItem as RunAgent)?.Id;
        var draftModel = model.Text;
        agentStatus.Text = "Loading run agents…";
        try
        {
            var options = await client.ListRunAgentsAsync(token);
            if (!IsCurrent()) return;
            var eligible = options.Where(option => option.Enabled && option.Installed).ToArray();
            agent.ItemsSource = eligible;
            agent.SelectedItem = eligible.FirstOrDefault(option => option.Id == previousId);
            model.Text = draftModel;
            agentStatus.Text = eligible.Length == 0 ? "No linked agent is installed on this Harness server." : "";
        }
        catch (ApiException error) when (error.Kind is not (ApiErrorKind.Unauthorized or ApiErrorKind.Forbidden))
        {
            if (IsCurrent()) agentStatus.Text = $"Could not load run agents. {error.Message}";
        }
    }

    async Task StartRunAsync(CancellationToken token)
    {
        if (!creation.IsVisible || !canReadRuns || startNeedsVerification || agent.SelectedItem is not RunAgent chosen)
            return;

        var path = repo.Text ?? "";
        var requestPrompt = prompt.Text ?? "";
        var requestModel = model.Text?.Trim();
        if (!path.StartsWith('/') || path.Length > 4096 || path.Contains('\0'))
        {
            creationStatus.Text = "Enter an absolute repository path on the Harness server, starting with /.";
            return;
        }
        if (string.IsNullOrWhiteSpace(requestPrompt) || requestPrompt.Length > 20000)
        {
            creationStatus.Text = "Enter a prompt of up to 20,000 characters.";
            return;
        }
        if (requestModel?.Length > 200)
        {
            creationStatus.Text = "Enter a model of up to 200 characters.";
            return;
        }

        creationStatus.Text = "Starting run…";
        string id;
        try
        {
            id = await client.StartRunAsync(chosen.Id, path, requestPrompt,
                string.IsNullOrEmpty(requestModel) ? null : requestModel, token);
        }
        catch (ApiException error) when (error.Kind != ApiErrorKind.Unauthorized)
        {
            if (!IsCurrent()) return;
            if (error is { Status: 403, Error: "step_up_required" })
            {
                startNeedsVerification = true;
                creationStatus.Text = "Verify your identity before starting this run.";
                return;
            }
            if (error.Kind == ApiErrorKind.Forbidden) throw;
            creationStatus.Text = error switch
            {
                { Kind: ApiErrorKind.Transport or ApiErrorKind.Decoding } =>
                    "The server did not confirm the new run. Check recent runs before trying again.",
                _ => $"Could not start the run. {error.Message}"
            };
            return;
        }

        if (!IsCurrent()) return;
        selectedId = id;
        ClearCreation();
        await ReadRunsAsync(token, "Run created.", id);
    }

    static string Text(RunSummary run) => $"{run.State} · {run.AgentId}\n{run.Repo}\nRun ID {run.Id}";

    Task SelectAsync(RunSummary run)
    {
        if (!runs.Any(current => ReferenceEquals(current, run))) return Task.CompletedTask;
        return RunAsync(token =>
        {
            if (selectedId != run.Id) ClearDetail();
            selectedId = run.Id;
            return ReadDetailAsync(run.Id, token);
        });
    }

    async Task ReadDetailAsync(string id, CancellationToken token, string message = "")
    {
        detailFresh = false;
        status.Text = Join(message, "Loading run detail…");
        try
        {
            var detail = await client.GetRunDetailAsync(id, token);
            if (!IsCurrent()) return;

            details.Children.Clear();
            currentDetail = detail;
            detailFresh = true;
            if (!detail.Run.IsActive && verificationRunId == id) verificationRunId = null;
            if (detail.Run.IsActive && verificationRunId == id && message.Length == 0)
                message = "Verify your identity before canceling this run.";
            status.Text = message;
            ShowDetail(detail);
        }
        catch (ApiException error) when (error.Kind is not (ApiErrorKind.Unauthorized or ApiErrorKind.Forbidden))
        {
            if (!IsCurrent()) return;
            if (error.Status == 404)
            {
                if (verificationRunId == id) verificationRunId = null;
                selectedId = null;
                ClearDetail();
                status.Text = Join(message, "This run is no longer available.");
                return;
            }
            var failure = Join(message, $"Could not load run details. {error.Message}");
            status.Text = Join(failure, currentDetail is null ? "" : $"Showing the last loaded detail for run {currentDetail.Run.Id}.");
        }
    }

    void ShowDetail(RunDetail detail)
    {
        var run = detail.Run;
        details.Children.Add(new TextBlock { Text = "Run detail", FontWeight = FontWeight.SemiBold });
        AddDetail(Text(run));
        AddDetail($"Created {Time(run.CreatedAt)}");
        if (run.StartedAt is long started) AddDetail($"Started {Time(started)}");
        if (run.EndedAt is long ended) AddDetail($"Ended {Time(ended)}");
        if (run.MemberId is { Length: > 0 } member) AddDetail($"Member {member}");
        if (run.Model is { Length: > 0 } model) AddDetail($"Model {model}");
        if (run.Branch is { Length: > 0 } branch) AddDetail($"Branch {branch}");
        if (run.Reason is { Length: > 0 } reason) AddDetail($"Reason {reason}");
        AddDetail($"Tokens · {run.InputTokens:N0} input · {run.OutputTokens:N0} output");
        details.Children.Add(new TextBlock { Text = "Prompt", FontWeight = FontWeight.SemiBold });
        AddDetail(run.Prompt);
        details.Children.Add(new TextBlock { Text = "Events", FontWeight = FontWeight.SemiBold });
        if (detail.Events.Length == 0) AddDetail("No events yet.");
        foreach (var entry in detail.Events)
        {
            var fields = new[] { Time(entry.Ts), entry.Kind, entry.ToolName,
                entry.ExitCode is long code ? $"Exit {code}" : null, entry.GuardLayer, entry.GuardVerdict, entry.GuardRule };
            var summary = string.Join(" · ", fields.Where(field => !string.IsNullOrWhiteSpace(field)));
            AddDetail(summary);
            if (!string.IsNullOrEmpty(entry.Command)) AddDetail(entry.Command);
            if (!string.IsNullOrEmpty(entry.Body)) AddDetail(entry.Body);
        }
    }

    void AddDetail(string text) => details.Children.Add(new SelectableTextBlock { Text = text, TextWrapping = TextWrapping.Wrap });

    static string Time(long timestamp) => DateTimeOffset.FromUnixTimeMilliseconds(timestamp).ToLocalTime().ToString("g");

    async Task CancelRunAsync(CancellationToken token)
    {
        if (!detailFresh || currentDetail?.Run is not { IsActive: true } run || verificationRunId == run.Id ||
            cancellationRequested.Contains(run.Id))
            return;

        status.Text = "Requesting cancellation…";
        string message;
        try
        {
            await client.CancelRunAsync(run.Id, token);
            if (!IsCurrent()) return;
            cancellationRequested.Add(run.Id);
            message = "Run cancellation requested.";
        }
        catch (ApiException error) when (error.Kind != ApiErrorKind.Unauthorized)
        {
            if (!IsCurrent()) return;
            if (error is { Status: 403, Error: "step_up_required" })
            {
                verificationRunId = run.Id;
                status.Text = "Verify your identity before canceling this run.";
                return;
            }
            if (error.Kind == ApiErrorKind.Forbidden) throw;
            message = error switch
            {
                { Status: 404 } => "This run is no longer live.",
                { Kind: ApiErrorKind.Transport or ApiErrorKind.Decoding } => "The server did not confirm cancellation.",
                _ => $"Could not cancel this run. {error.Message}"
            };
        }
        await ReadRunsAsync(token, message);
    }

    async Task VerifyAsync(CancellationToken token, bool forStart)
    {
        if (forStart && (!creation.IsVisible || !startNeedsVerification)) return;
        if (!forStart && (!detailFresh || currentDetail?.Run is not { IsActive: true } run || verificationRunId != run.Id)) return;
        var target = forStart ? creationStatus : status;
        using var request = CancellationTokenSource.CreateLinkedTokenSource(token);
        verifyingStart = forStart;
        verification = request;
        UpdateButtons();
        target.Text = "Continue verification in your browser…";
        try
        {
            var verified = await session.BrowserStepUpAsync(openBrowser, request.Token);
            if (!IsCurrent()) return;
            if (verified)
            {
                if (forStart) startNeedsVerification = false;
                else verificationRunId = null;
            }
            target.Text = verified
                ? (forStart ? "Identity verified. Choose Start run again." : "Identity verified. Choose Cancel run again.")
                : "Identity verification did not complete.";
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested)
        {
            if (IsCurrent()) target.Text = "Identity verification canceled.";
        }
        finally { verification = null; }
    }

    void ClearDetail()
    {
        detailFresh = false;
        currentDetail = null;
        details.Children.Clear();
        UpdateButtons();
    }

    void ClearRuns()
    {
        canReadRuns = false;
        ClearCreation();
        selectedId = null;
        verificationRunId = null;
        cancellationRequested.Clear();
        runs = [];
        rows.Children.Clear();
        ClearDetail();
        status.Text = "";
    }

    void ClearCreation()
    {
        creation.IsVisible = false;
        startNeedsVerification = false;
        agent.SelectedItem = null;
        agent.ItemsSource = null;
        repo.Text = prompt.Text = model.Text = "";
        creationStatus.Text = agentStatus.Text = "";
        UpdateButtons();
    }

    static StackPanel Field(string name, Control input)
    {
        AutomationProperties.SetName(input, name);
        return new StackPanel { Spacing = 3, Children = { new TextBlock { Text = name }, input } };
    }

    static Button NamedButton(string label)
    {
        var button = new Button { Content = label };
        AutomationProperties.SetName(button, label);
        return button;
    }

    static string Join(string message, string detail) =>
        message.Length == 0 ? detail : detail.Length == 0 ? message : $"{message} {detail}";

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        lifetime.Cancel();
        lifetime.Dispose();
        ClearRuns();
    }
}
