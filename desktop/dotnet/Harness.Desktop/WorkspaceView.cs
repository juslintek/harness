using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Controls.Templates;
using Harness.Core;

namespace Harness.Desktop;

public sealed class WorkspaceView : UserControl, IDisposable
{
    readonly DesktopSession session;
    readonly ApiClient client;
    readonly long generation;
    readonly string userId;
    CancellationTokenSource lifetime = new();
    readonly StackPanel root = new() { Spacing = 10 };
    readonly ComboBox organisations = Named(new ComboBox { MinWidth = 210 }, "Organisation");
    readonly ComboBox projects = Named(new ComboBox { MinWidth = 260, IsEnabled = false }, "Project");
    readonly TextBlock status = new() { TextWrapping = Avalonia.Media.TextWrapping.Wrap };
    OrgView[] orgs = [];
    BoardView? board;
    long orgVersion;
    long projectVersion;
    bool updating;
    bool active;
    bool disposed;
    bool organisationsLoading;
    string? selectedOrgSlug;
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
        Content = new ScrollViewer { Content = root };
        organisations.SelectionChanged += OrganisationChanged;
        projects.SelectionChanged += ProjectChanged;
    }

    public void Activate()
    {
        if (active || disposed || !IsCurrent()) return;
        active = true;
        if (orgs.Length == 0 && !organisationsLoading) _ = LoadOrganisationsAsync();
        else if (selectedOrgSlug is not null) _ = LoadProjectsAsync(selectedOrgSlug, restoreSelection: true);
    }

    public void Deactivate()
    {
        active = false;
        orgVersion++;
        projectVersion++;
        organisationsLoading = false;
        lifetime.Cancel();
        lifetime.Dispose();
        lifetime = new CancellationTokenSource();
        board?.Deactivate();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        active = false;
        orgVersion++;
        projectVersion++;
        lifetime.Cancel();
        lifetime.Dispose();
        organisations.SelectionChanged -= OrganisationChanged;
        projects.SelectionChanged -= ProjectChanged;
        board?.Dispose();
        board = null;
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
            if (CurrentOrg(version, capturedClient))
            {
                organisationsLoading = false;
                HandleError(error);
            }
            updating = false;
        }
    }

    void OrganisationChanged(object? sender, SelectionChangedEventArgs args)
    {
        if (updating || !CanStart()) return;
        if (organisations.SelectedItem is not OrgView selected)
        {
            orgVersion++;
            projectVersion++;
            selectedOrgSlug = null;
            selectedProjectId = null;
            ResetProjectSelection();
            SetStatus("Choose an organisation.");
            return;
        }
        selectedOrgSlug = selected.Slug;
        selectedProjectId = null;
        ResetProjectSelection();
        _ = LoadProjectsAsync(selectedOrgSlug, restoreSelection: false);
    }

    void ProjectChanged(object? sender, SelectionChangedEventArgs args)
    {
        if (updating || !CanStart()) return;
        if (projects.SelectedItem is not ProjectView selected)
        {
            projectVersion++;
            selectedProjectId = null;
            RemoveBoard();
            projects.IsEnabled = selectedOrgSlug is not null && projects.Items.OfType<ProjectView>().Any();
            SetStatus(selectedOrgSlug is null ? "Choose an organisation." : "Choose a project.");
            return;
        }
        selectedProjectId = selected.Id;
        _ = LoadProjectAsync(selected);
    }

    async Task LoadProjectsAsync(string slug, bool restoreSelection)
    {
        if (!CanStart()) return;
        var version = ++orgVersion;
        var capturedClient = client;
        if (restoreSelection) projects.IsEnabled = false;
        SetStatus("Loading projects…");
        try
        {
            var workspace = await capturedClient.GetWorkspaceAsync(slug, lifetime.Token);
            if (!CurrentOrg(version, capturedClient) || selectedOrgSlug != slug ||
                organisations.SelectedItem is not OrgView current || current.Slug != slug) return;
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
            }
            else await LoadProjectAsync(selected);
        }
        catch (Exception error)
        {
            if (CurrentOrg(version, capturedClient))
            {
                updating = false;
                projects.IsEnabled = false;
                HandleError(error, requeryOnAccessLoss: true);
            }
        }
    }

    async Task LoadProjectAsync(ProjectView selected)
    {
        var version = ++projectVersion;
        var projectId = selected.Id;
        var capturedClient = client;
        var orgSlug = selectedOrgSlug;
        RemoveBoard();
        projects.IsEnabled = false;
        SetStatus("Loading tasks…");
        try
        {
            var tasks = await capturedClient.ListTasksAsync(projectId, lifetime.Token);
            if (!CurrentProject(version, capturedClient) || selectedProjectId != projectId || selectedOrgSlug != orgSlug ||
                projects.SelectedItem is not ProjectView current || current.Id != projectId) return;
            projects.IsEnabled = true;
            board = new BoardView(session, capturedClient, generation, projectId, tasks);
            board.AccessLost += BoardAccessLost;
            root.Children.Add(board);
            board.Activate();
            SetStatus(tasks.Length == 0 ? "This project has no tasks." : $"{tasks.Length} tasks loaded.");
        }
        catch (Exception error)
        {
            if (CurrentProject(version, capturedClient))
            {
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

    void RemoveBoard()
    {
        if (board is null) return;
        board.AccessLost -= BoardAccessLost;
        root.Children.Remove(board);
        board.Dispose();
        board = null;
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
            selectedProjectId = null;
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
