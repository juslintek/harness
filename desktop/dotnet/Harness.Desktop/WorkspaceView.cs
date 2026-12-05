using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Controls.Templates;
using Avalonia.Threading;
using Harness.Core;

namespace Harness.Desktop;

public sealed class WorkspaceView : UserControl, IDisposable
{
    readonly DesktopSession session;
    readonly ApiClient client;
    readonly long generation;
    readonly string userId;
    readonly ProjectOperationState operationState = new();
    CancellationTokenSource lifetime = new();
    readonly StackPanel root = new() { Spacing = 10 };
    readonly ComboBox organisations = Named(new ComboBox { MinWidth = 210 }, "Organisation");
    readonly ComboBox projects = Named(new ComboBox { MinWidth = 260, IsEnabled = false }, "Project");
    readonly TextBlock status = new() { TextWrapping = Avalonia.Media.TextWrapping.Wrap };
    readonly TextBlock realtimeStatus = Named(new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Realtime status");
    OrgView[] orgs = [];
    BoardView? board;
    ChatView? chatView;
    long orgVersion;
    long projectVersion;
    long refreshScopeVersion;
    long activationVersion;
    bool updating;
    bool active;
    bool disposed;
    bool organisationsLoading;
    bool refreshPending;
    Task? refreshPump;
    CancellationTokenSource? realtimeLifetime;
    Task? realtimeTask;
    CancellationTokenSource? fallbackLifetime;
    string? selectedOrgSlug;
    string? selectedOrgId;
    string? selectedProjectId;

    public WorkspaceView(DesktopSession session)
    {
        this.session = session;
        client = session.Client ?? throw new InvalidOperationException("The session is not connected.");
        generation = session.Generation;
        userId = session.CurrentUser?.Id ?? throw new InvalidOperationException("The session is not signed in.");
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        header.Children.Add(Label("Organisation"));
        header.Children.Add(organisations);
        header.Children.Add(Label("Project"));
        header.Children.Add(projects);
        root.Children.Add(header);
        AutomationProperties.SetName(status, "Workspace status");
        root.Children.Add(status);
        root.Children.Add(realtimeStatus);
        Content = new ScrollViewer { Content = root };
        organisations.SelectionChanged += OrganisationChanged;
        projects.SelectionChanged += ProjectChanged;
        operationState.Changed += OperationStateChanged;
    }

    public void Activate()
    {
        if (active || disposed || !IsCurrent()) return;
        active = true;
        activationVersion++;
        fallbackLifetime = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        _ = RunFallbackAsync(activationVersion, fallbackLifetime.Token);
        chatView?.Activate();
        if (orgs.Length == 0 && !organisationsLoading) _ = LoadOrganisationsAsync();
        else if (selectedOrgSlug is not null)
        {
            if (board is null) _ = LoadProjectsAsync(selectedOrgSlug, restoreSelection: true);
            else
            {
                board.Activate();
                EnqueueRefresh();
            }
        }
    }

    public void Deactivate()
    {
        active = false;
        refreshScopeVersion++;
        activationVersion++;
        StopFallback();
        orgVersion++;
        projectVersion++;
        organisationsLoading = false;
        lifetime.Cancel();
        lifetime.Dispose();
        operationState.CancelOperations();
        lifetime = new CancellationTokenSource();
        board?.Deactivate();
        chatView?.Deactivate();
        StopRealtime();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        active = false;
        refreshScopeVersion++;
        activationVersion++;
        StopFallback();
        orgVersion++;
        projectVersion++;
        lifetime.Cancel();
        lifetime.Dispose();
        operationState.Invalidate();
        operationState.Changed -= OperationStateChanged;
        organisations.SelectionChanged -= OrganisationChanged;
        projects.SelectionChanged -= ProjectChanged;
        StopRealtime();
        board?.Dispose();
        board = null;
        chatView?.Dispose();
        chatView = null;
        lifetime.Dispose();
    }

    async Task LoadOrganisationsAsync()
    {
        if (!CanStart()) return;
        if (organisationsLoading) return;
        organisationsLoading = true;
        var version = ++orgVersion;
        var capturedClient = client;
        SetStatus("Loading organisations…");
        try
        {
            var loaded = await capturedClient.ListOrgsAsync(lifetime.Token);
            if (!CurrentOrg(version, capturedClient)) return;
            orgs = loaded;
            organisationsLoading = false;
            updating = true;
            organisations.ItemsSource = orgs;
            organisations.ItemTemplate = new FuncDataTemplate<OrgView>((org, _) => new TextBlock { Text = org?.Name ?? "" });
            organisations.SelectedItem = null;
            projects.ItemsSource = null;
            updating = false;
            SetStatus(orgs.Length == 0 ? "No organisations are available." : "Choose an organisation.");
        }
        catch (Exception error)
        {
            if (ExpireSessionIfUnauthorized(error)) return;
            if (CurrentOrg(version, capturedClient))
            {
                organisationsLoading = false;
                HandleError(error);
                updating = false;
            }
        }
    }

    void OrganisationChanged(object? sender, SelectionChangedEventArgs args)
    {
        if (updating || !CanStart()) return;
        if (organisations.SelectedItem is not OrgView selected)
        {
            refreshScopeVersion++;
            orgVersion++;
            projectVersion++;
            selectedOrgSlug = null;
            selectedOrgId = null;
            selectedProjectId = null;
            RemoveChat();
            StopRealtime();
            ResetProjectSelection();
            SetStatus("Choose an organisation.");
            return;
        }
        refreshScopeVersion++;
        selectedOrgSlug = selected.Slug;
        selectedOrgId = selected.Id;
        RemoveChat();
        selectedProjectId = null;
        ResetProjectSelection();
        _ = LoadProjectsAsync(selectedOrgSlug, restoreSelection: false);
    }

    void ProjectChanged(object? sender, SelectionChangedEventArgs args)
    {
        if (updating || !CanStart()) return;
        if (projects.SelectedItem is not ProjectView selected)
        {
            refreshScopeVersion++;
            projectVersion++;
            selectedProjectId = null;
            RemoveBoard();
            projects.IsEnabled = selectedOrgSlug is not null && projects.Items.OfType<ProjectView>().Any();
            SetStatus(selectedOrgSlug is null ? "Choose an organisation." : "Choose a project.");
            return;
        }
        refreshScopeVersion++;
        selectedProjectId = selected.Id;
        _ = LoadProjectAsync(selected);
    }

    async Task LoadProjectsAsync(string slug, bool restoreSelection)
    {
        if (!CanStart()) return;
        var version = ++orgVersion;
        var accessRevision = operationState.AccessRevision;
        var capturedClient = client;
        if (restoreSelection) projects.IsEnabled = false;
        SetStatus("Loading projects…");
        try
        {
            var workspace = await capturedClient.GetWorkspaceAsync(slug, lifetime.Token);
            if (!CurrentOrg(version, capturedClient)) return;
            if (operationState.AccessRevision != accessRevision)
            {
                if (selectedOrgSlug == slug) EnqueueRefresh();
                return;
            }
            if (selectedOrgSlug != slug || organisations.SelectedItem is not OrgView current || current.Slug != slug) return;
            selectedOrgId = workspace.Org.Id;
            if (chatView is null)
            {
                chatView = new ChatView(session, workspace.Org.Id, workspace.Org.Slug, workspace.Me.Id);
                root.Children.Add(chatView);
                chatView.Activate();
            }
            updating = true;
            projects.ItemsSource = workspace.Projects;
            projects.ItemTemplate = new FuncDataTemplate<ProjectView>((project, _) => new TextBlock
            {
                Text = project is null ? "" : $"{project.Name} ({project.Key})",
            });
            var latestProjectId = selectedProjectId;
            var selected = latestProjectId is null ? null : workspace.Projects.FirstOrDefault(project => project.Id == latestProjectId);
            projects.SelectedItem = selected;
            projects.IsEnabled = workspace.Projects.Length > 0;
            updating = false;
            if (selected is null)
            {
                if (selectedProjectId is { } inaccessibleProject) operationState.ResolveAccess(inaccessibleProject, accessRevision);
                selectedProjectId = null;
                RemoveBoard();
                SetStatus(workspace.Projects.Length == 0 ? "This organisation has no projects." : "Choose a project.");
                return;
            }
            selectedProjectId = selected.Id;
            if (board is not null)
            {
                board.Activate();
                SetStatus("Project selected.");
                StartRealtime();
            }
            else await LoadProjectAsync(selected);
        }
        catch (Exception error)
        {
            if (ExpireSessionIfUnauthorized(error)) return;
            if (CurrentOrg(version, capturedClient))
            {
                if (operationState.AccessRevision != accessRevision)
                {
                    EnqueueRefresh();
                    return;
                }
                updating = false;
                projects.IsEnabled = false;
                HandleError(error, requeryOnAccessLoss: true);
            }
        }
    }

    async Task LoadProjectAsync(ProjectView selected)
    {
        var version = ++projectVersion;
        var accessRevision = operationState.AccessRevision;
        var projectId = selected.Id;
        var capturedClient = client;
        var orgSlug = selectedOrgSlug;
        var orgId = selectedOrgId;
        RemoveBoard();
        projects.IsEnabled = false;
        SetStatus("Loading tasks…");
        try
        {
            var tasks = await capturedClient.ListTasksAsync(projectId, lifetime.Token);
            if (!CurrentProject(version, capturedClient)) return;
            if (operationState.AccessRevision != accessRevision)
            {
                if (selectedProjectId == projectId) EnqueueRefresh();
                return;
            }
            if (selectedProjectId != projectId || selectedOrgSlug != orgSlug || selectedOrgId != orgId || orgId is null ||
                projects.SelectedItem is not ProjectView current || current.Id != projectId) return;
            projects.IsEnabled = true;
            board = new BoardView(session, capturedClient, generation, orgId, projectId, tasks, operationState);
            board.AccessLost += BoardAccessLost;
            board.RefreshRequested += BoardRefreshRequested;
            root.Children.Add(board);
            board.Activate();
            SetStatus(tasks.Length == 0 ? "This project has no tasks." : $"{tasks.Length} tasks loaded.");
            StartRealtime();
        }
        catch (Exception error)
        {
            if (ExpireSessionIfUnauthorized(error)) return;
            if (CurrentProject(version, capturedClient))
            {
                if (operationState.AccessRevision != accessRevision)
                {
                    EnqueueRefresh();
                    return;
                }
                projects.IsEnabled = true;
                HandleError(error, requeryOnAccessLoss: true);
            }
        }
    }

    void ResetProjectSelection()
    {
        projectVersion++;
        updating = true;
        projects.ItemsSource = null;
        projects.SelectedItem = null;
        projects.IsEnabled = false;
        updating = false;
        RemoveBoard();
    }

    void RemoveChat()
    {
        if (chatView is null) return;
        root.Children.Remove(chatView);
        chatView.Dispose();
        chatView = null;
    }

    void RemoveBoard()
    {
        if (board is null) return;
        board.AccessLost -= BoardAccessLost;
        board.RefreshRequested -= BoardRefreshRequested;
        root.Children.Remove(board);
        board.Dispose();
        board = null;
        StopRealtime();
    }

    void BoardAccessLost(BoardView source)
    {
        if (!ReferenceEquals(board, source) || !CanStart()) return;
        RemoveBoard();
        selectedProjectId = null;
        updating = true;
        projects.ItemsSource = null;
        projects.SelectedItem = null;
        projects.IsEnabled = false;
        updating = false;
        SetStatus("Project access changed. Checking available projects…");
        if (selectedOrgSlug is not null) _ = LoadProjectsAsync(selectedOrgSlug, restoreSelection: false);
    }

    void BoardRefreshRequested(BoardView source)
    {
        if (CanStart() && source.ProjectId == selectedProjectId) EnqueueRefresh();
    }

    void OperationStateChanged(string changedProject)
    {
        if (!CanStart() || selectedProjectId != changedProject) return;
        if (operationState.IsAccessQuarantined(changedProject))
        {
            board?.BeginAccessRecheck();
            EnqueueRefresh();
        }
        board?.RefreshOperationControls();
    }

    public void WindowActivated()
    {
        if (active && board is not null) EnqueueRefresh();
    }

    void EnqueueRefresh()
    {
        if (!CanStart() || selectedOrgSlug is null) return;
        refreshPending = true;
        if (refreshPump is null || refreshPump.IsCompleted) refreshPump = DrainRefreshesAsync();
    }

    async Task RunFallbackAsync(long capturedActivation, CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                await Task.Delay(TimeSpan.FromSeconds(30), token);
                await Dispatcher.UIThread.InvokeAsync(() =>
                {
                    var window = TopLevel.GetTopLevel(this) as Window;
                    if (capturedActivation == activationVersion && CanStart() && selectedOrgSlug is not null &&
                        window is { IsVisible: true, WindowState: not WindowState.Minimized }) EnqueueRefresh();
                });
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    void StopFallback()
    {
        fallbackLifetime?.Cancel();
        fallbackLifetime?.Dispose();
        fallbackLifetime = null;
    }

    async Task DrainRefreshesAsync()
    {
        try
        {
            while (refreshPending && CanStart())
            {
                refreshPending = false;
                var slug = selectedOrgSlug;
                var projectId = selectedProjectId;
                var version = orgVersion;
                var scopeVersion = refreshScopeVersion;
                var capturedAccessRevision = operationState.AccessRevision;
                var capturedClient = client;
                if (slug is null) continue;
                SetStatus("Rechecking workspace…");
                if (projectId is not null) projects.IsEnabled = false;
                try
                {
                    var workspace = await capturedClient.GetWorkspaceAsync(slug, lifetime.Token);
                    if (!CurrentRefreshScope(capturedClient, slug, projectId, version, scopeVersion)) continue;
                    if (capturedAccessRevision != operationState.AccessRevision)
                    {
                        refreshPending = true;
                        continue;
                    }
                    selectedOrgId = workspace.Org.Id;
                    var currentProjects = projects.Items.OfType<ProjectView>().ToArray();
                    if (!currentProjects.Select(item => item.Id).SequenceEqual(workspace.Projects.Select(item => item.Id)))
                    {
                        updating = true;
                        projects.ItemsSource = workspace.Projects;
                        projects.ItemTemplate = new FuncDataTemplate<ProjectView>((project, _) => new TextBlock
                        {
                            Text = project is null ? "" : $"{project.Name} ({project.Key})",
                        });
                        projects.SelectedItem = projectId is null ? null : workspace.Projects.FirstOrDefault(item => item.Id == projectId);
                        updating = false;
                    }
                    projects.IsEnabled = workspace.Projects.Length > 0;
                    var selectedProject = projectId is null ? null : workspace.Projects.FirstOrDefault(item => item.Id == projectId);
                    if (projectId is not null && selectedProject is null)
                    {
                        selectedProjectId = null;
                        projects.SelectedItem = null;
                        projects.IsEnabled = workspace.Projects.Length > 0;
                        RemoveBoard();
                        operationState.ResolveAccess(projectId, capturedAccessRevision);
                        SetStatus("Project access changed. Choose an available project.");
                        continue;
                    }
                    SetStatus(projectId is null ? "Choose a project." : "Project selected.");
                    if (board is null && selectedProject is not null)
                    {
                        await LoadProjectAsync(selectedProject);
                        if (!CurrentRefreshScope(capturedClient, slug, projectId, version, scopeVersion)) continue;
                    }
                    if (board is not null && selectedProjectId == projectId)
                    {
                        var refreshed = await board.RefreshFromWorkspaceAsync();
                        if (!CurrentRefreshScope(capturedClient, slug, projectId, version, scopeVersion)) continue;
                        if (capturedAccessRevision != operationState.AccessRevision)
                        {
                            refreshPending = true;
                            continue;
                        }
                        if (refreshed)
                        {
                            operationState.ResolveAccess(projectId!, capturedAccessRevision);
                            board.ConfirmAccessRechecked();
                        }
                    }
                    StartRealtime();
                }
                catch (Exception error)
                {
                    if (ExpireSessionIfUnauthorized(error)) continue;
                    if (!CurrentRefreshScope(capturedClient, slug, projectId, version, scopeVersion)) continue;
                    if (capturedAccessRevision != operationState.AccessRevision)
                    {
                        refreshPending = true;
                        continue;
                    }
                    projects.IsEnabled = projects.Items.OfType<ProjectView>().Any();
                    if (error is ApiException { Status: 403 or 404 })
                    {
                        HandleError(error, requeryOnAccessLoss: true);
                        continue;
                    }
                    if (error is ApiException { Kind: ApiErrorKind.Unauthorized })
                    {
                        session.ExpireIfCurrent(generation, client);
                        continue;
                    }
                    SetStatus($"Could not recheck workspace: {error.Message}. Refresh to retry.");
                    if (board is not null) board.SetRefreshFailure(error);
                }
            }
        }
        finally
        {
            refreshPump = null;
            if (refreshPending && CanStart()) EnqueueRefresh();
        }
    }

    void StartRealtime()
    {
        if (!CanStart() || selectedOrgId is null || selectedProjectId is null || board is null ||
            realtimeTask is { IsCompleted: false }) return;
        realtimeLifetime = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var token = realtimeLifetime.Token;
        var capturedClient = client;
        var capturedOrg = selectedOrgId;
        var capturedProject = selectedProjectId;
        var capturedScope = refreshScopeVersion;
        realtimeTask = WatchRealtimeAsync(capturedClient, capturedOrg, capturedProject, capturedScope, token);
    }

    async Task WatchRealtimeAsync(ApiClient capturedClient, string capturedOrg, string capturedProject, long capturedScope,
        CancellationToken token)
    {
        var delay = 1;
        while (CurrentRealtime(capturedClient, capturedOrg, capturedProject, capturedScope, token))
        {
            try
            {
                await foreach (var taskId in capturedClient.WatchOrgTasksAsync(capturedOrg, capturedProject, token)
                    .WithCancellation(token))
                {
                    if (!CurrentRealtime(capturedClient, capturedOrg, capturedProject, capturedScope, token)) return;
                    if (taskId is null)
                    {
                        realtimeStatus.Text = "Live updates connected.";
                        delay = 1;
                    }
                    EnqueueRefresh();
                }
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (ApiException error) when (error.Kind == ApiErrorKind.Unauthorized)
            {
                session.ExpireIfCurrent(generation, capturedClient);
                return;
            }
            catch (ApiException error) when (error.Status is 403 or 404)
            {
                if (!CurrentRealtime(capturedClient, capturedOrg, capturedProject, capturedScope, token)) return;
                realtimeStatus.Text = "Live updates were refused. Rechecking workspace access.";
                EnqueueRefresh();
            }
            catch (Exception error)
            {
                if (!CurrentRealtime(capturedClient, capturedOrg, capturedProject, capturedScope, token)) return;
                realtimeStatus.Text = $"Live updates disconnected: {error.Message}. Reconnecting…";
            }
            if (!CurrentRealtime(capturedClient, capturedOrg, capturedProject, capturedScope, token)) return;
            try { await Task.Delay(TimeSpan.FromSeconds(delay), token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            delay = Math.Min(delay * 2, 30);
        }
    }

    bool CurrentRealtime(ApiClient capturedClient, string capturedOrg, string capturedProject, long capturedScope,
        CancellationToken token) => !token.IsCancellationRequested && CanStart() && ReferenceEquals(capturedClient, client) &&
        capturedOrg == selectedOrgId && capturedProject == selectedProjectId && capturedScope == refreshScopeVersion;

    bool CurrentRefreshScope(ApiClient capturedClient, string slug, string? projectId, long version, long capturedScope) =>
        CurrentOrg(version, capturedClient) && selectedOrgSlug == slug && selectedProjectId == projectId &&
        refreshScopeVersion == capturedScope;

    void StopRealtime()
    {
        realtimeLifetime?.Cancel();
        realtimeLifetime?.Dispose();
        realtimeLifetime = null;
        realtimeTask = null;
        realtimeStatus.Text = "Live updates stopped.";
    }

    void HandleError(Exception error, bool requeryOnAccessLoss = false)
    {
        if (error is ApiException { Kind: ApiErrorKind.Unauthorized })
        {
            session.ExpireIfCurrent(generation, client);
            return;
        }
        if (requeryOnAccessLoss && error is ApiException { Status: 403 or 404 })
        {
            orgs = [];
            selectedOrgSlug = null;
            selectedOrgId = null;
            selectedProjectId = null;
            RemoveChat();
            StopRealtime();
            ResetProjectSelection();
            updating = true;
            organisations.SelectedItem = null;
            updating = false;
            SetStatus("Access changed. Checking available organisations…");
            _ = LoadOrganisationsAsync();
            return;
        }
        SetStatus($"Could not load this selection: {error.Message}");
    }

    bool ExpireSessionIfUnauthorized(Exception error)
    {
        if (error is not ApiException { Kind: ApiErrorKind.Unauthorized }) return false;
        session.ExpireIfCurrent(generation, client);
        return true;
    }

    bool CanStart() => active && IsCurrent() && !lifetime.IsCancellationRequested;
    bool IsCurrent() => !disposed && session.Generation == generation && ReferenceEquals(session.Client, client) &&
        session.CurrentUser?.Id == userId && session.Phase == DesktopPhase.Authenticated;
    bool CurrentOrg(long version, ApiClient captured) => CanStart() && version == orgVersion && ReferenceEquals(captured, client);
    bool CurrentProject(long version, ApiClient captured) => CanStart() && version == projectVersion && ReferenceEquals(captured, client);
    void SetStatus(string text) => status.Text = text;

    static TextBlock Label(string text) => new() { Text = text, VerticalAlignment = VerticalAlignment.Center };
    static T Named<T>(T control, string name) where T : Control
    {
        AutomationProperties.SetName(control, name);
        return control;
    }
}

sealed class ProjectOperationState
{
    readonly Dictionary<(string Project, string Target), long> busy = [];
    readonly Dictionary<(string Project, string Target), long> uncertain = [];
    readonly Dictionary<(string Project, string Target), long> confirmedTargets = [];
    readonly Dictionary<string, long> confirmed = new(StringComparer.Ordinal);
    readonly HashSet<string> quarantined = new(StringComparer.Ordinal);
    CancellationTokenSource operationLifetime = new();
    long nextWriteId;
    long nextOutcomeRevision;
    long accessRevision;
    bool alive = true;
    public event Action<string>? Changed;

    public bool IsAlive => alive;
    public CancellationToken OperationToken => operationLifetime.Token;
    public long AccessRevision => accessRevision;
    public bool IsAccessQuarantined(string project) => alive && quarantined.Contains(project);
    public bool IsBusy(string project, string target) => alive && busy.ContainsKey((project, target));
    public bool IsUncertain(string project, string target) => alive && uncertain.ContainsKey((project, target));
    public bool IsConfirmedPending(string project, string target) => alive && confirmedTargets.ContainsKey((project, target));

    public void QuarantineAccess(string project)
    {
        if (!alive) return;
        accessRevision++;
        quarantined.Add(project);
        Changed?.Invoke(project);
    }

    public bool ResolveAccess(string project, long revision)
    {
        if (!alive || accessRevision != revision || !quarantined.Remove(project)) return false;
        accessRevision++;
        Changed?.Invoke(project);
        return true;
    }

    public void CancelOperations()
    {
        if (!alive) return;
        operationLifetime.Cancel();
        operationLifetime.Dispose();
        operationLifetime = new CancellationTokenSource();
    }
    public IReadOnlyDictionary<string, long> UncertainFor(string project) => alive
        ? uncertain.Where(pair => pair.Key.Project == project).ToDictionary(pair => pair.Key.Target, pair => pair.Value, StringComparer.Ordinal)
        : new Dictionary<string, long>(StringComparer.Ordinal);
    public long? ConfirmedRevision(string project) => alive && confirmed.TryGetValue(project, out var revision) ? revision : null;

    public bool TryBeginWrite(string project, string target, out long id)
    {
        var key = (project, target);
        if (!alive || busy.ContainsKey(key) || uncertain.ContainsKey(key))
        {
            id = 0;
            return false;
        }
        id = ++nextWriteId;
        busy.Add(key, id);
        Changed?.Invoke(project);
        return true;
    }

    public void FinishWrite(string project, string target, long id)
    {
        var key = (project, target);
        if (!alive || !busy.TryGetValue(key, out var owner) || owner != id) return;
        busy.Remove(key);
        Changed?.Invoke(project);
    }

    public IReadOnlyDictionary<string, long> ConfirmedFor(string project) => alive
        ? confirmedTargets.Where(pair => pair.Key.Project == project).ToDictionary(pair => pair.Key.Target, pair => pair.Value, StringComparer.Ordinal)
        : new Dictionary<string, long>(StringComparer.Ordinal);

    public long MarkUncertain(string project, string target)
    {
        if (!alive) return 0;
        var revision = ++nextOutcomeRevision;
        uncertain[(project, target)] = revision;
        Changed?.Invoke(project);
        return revision;
    }

    public bool ClearUncertain(string project, string target, long revision)
    {
        var key = (project, target);
        if (!alive || !uncertain.TryGetValue(key, out var current) || current != revision) return false;
        uncertain.Remove(key);
        Changed?.Invoke(project);
        return true;
    }

    public long MarkConfirmed(string project, string target)
    {
        if (!alive) return 0;
        var revision = ++nextOutcomeRevision;
        confirmed[project] = revision;
        confirmedTargets[(project, target)] = revision;
        Changed?.Invoke(project);
        return revision;
    }

    public bool ClearConfirmed(string project, long revision)
    {
        if (!alive || !confirmed.TryGetValue(project, out var current) || current != revision) return false;
        confirmed.Remove(project);
        foreach (var target in confirmedTargets.Where(pair => pair.Key.Project == project && pair.Value <= revision)
            .Select(pair => pair.Key).ToArray()) confirmedTargets.Remove(target);
        Changed?.Invoke(project);
        return true;
    }

    public bool ClearConfirmedTarget(string project, string target, long revision)
    {
        var key = (project, target);
        if (!alive || !confirmedTargets.TryGetValue(key, out var current) || current != revision) return false;
        confirmedTargets.Remove(key);
        Changed?.Invoke(project);
        return true;
    }

    public void Invalidate()
    {
        if (!alive) return;
        alive = false;
        operationLifetime.Cancel();
        operationLifetime.Dispose();
        busy.Clear();
        uncertain.Clear();
        confirmed.Clear();
        confirmedTargets.Clear();
        quarantined.Clear();
        Changed = null;
    }
}
