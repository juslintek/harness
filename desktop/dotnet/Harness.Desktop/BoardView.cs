using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Controls.Templates;
using Harness.Core;

namespace Harness.Desktop;

public sealed class BoardView : UserControl, IDisposable
{
    static readonly string[] Statuses = ["backlog", "todo", "in_progress", "in_review", "done", "blocked", "cancelled"];
    readonly DesktopSession session;
    readonly ApiClient client;
    readonly long generation;
    readonly string projectId;
    CancellationTokenSource lifetime = new();
    readonly StackPanel root = new() { Spacing = 10 };
    readonly StackPanel columns = new() { Orientation = Orientation.Horizontal, Spacing = 10 };
    readonly StackPanel inspector = new() { Spacing = 6, Margin = new Avalonia.Thickness(0, 8, 0, 0) };
    readonly TextBlock boardStatus = Named(new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Board status");
    readonly TextBlock taskStatus = Named(new TextBlock { Text = "Select a task to inspect it.", TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Task inspector");
    readonly Dictionary<string, ListBox> lists = new(StringComparer.Ordinal);
    TaskView[] tasks;
    long refreshVersion;
    long detailVersion;
    string? selectedTaskId;
    bool active;
    bool disposed;
    bool restoringSelection;
    bool hasActivated;
    public event Action<BoardView>? AccessLost;

    public BoardView(DesktopSession session, ApiClient client, long generation, string projectId, TaskView[] tasks)
    {
        this.session = session;
        this.client = client;
        this.generation = generation;
        this.projectId = projectId;
        this.tasks = Sort(tasks);
        var top = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        top.Children.Add(new TextBlock { Text = "Board", FontSize = 18, FontWeight = Avalonia.Media.FontWeight.SemiBold,
            VerticalAlignment = VerticalAlignment.Center });
        var refresh = Button("Refresh tasks", RefreshAsync);
        top.Children.Add(refresh);
        root.Children.Add(top);
        root.Children.Add(boardStatus);
        foreach (var status in Statuses)
        {
            var column = new StackPanel { Width = 220, Spacing = 6 };
            var heading = new TextBlock { Text = StatusName(status), FontWeight = Avalonia.Media.FontWeight.Medium };
            AutomationProperties.SetName(heading, $"{StatusName(status)} column");
            column.Children.Add(heading);
            var list = new ListBox { MinHeight = 110, MaxHeight = 300 };
            AutomationProperties.SetName(list, $"{StatusName(status)} tasks");
            list.ItemTemplate = new FuncDataTemplate<TaskView>((task, _) => TaskLabel(task));
            list.SelectionChanged += TaskSelected;
            lists.Add(status, list);
            column.Children.Add(list);
            columns.Children.Add(column);
        }
        root.Children.Add(new ScrollViewer { Content = columns, HorizontalScrollBarVisibility = Avalonia.Controls.Primitives.ScrollBarVisibility.Auto });
        inspector.Children.Add(new TextBlock { Text = "Task details", FontSize = 18, FontWeight = Avalonia.Media.FontWeight.SemiBold });
        inspector.Children.Add(taskStatus);
        root.Children.Add(inspector);
        Content = root;
        RenderTasks(null);
    }

    public void Activate()
    {
        if (active || disposed || !IsCurrent()) return;
        active = true;
        if (hasActivated) RefreshAsync();
        else hasActivated = true;
    }

    public void Deactivate()
    {
        if (!active) return;
        active = false;
        refreshVersion++;
        detailVersion++;
        lifetime.Cancel();
        lifetime.Dispose();
        lifetime = new CancellationTokenSource();
        if (boardStatus.Text == "Refreshing tasks…") SetBoardStatus("Refresh paused while this workspace is inactive.");
        if (taskStatus.Text == "Loading task details…") taskStatus.Text = "Task details paused while this workspace is inactive.";
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        active = false;
        refreshVersion++;
        detailVersion++;
        lifetime.Cancel();
        lifetime.Dispose();
        foreach (var list in lists.Values) list.SelectionChanged -= TaskSelected;
        lifetime.Dispose();
    }

    void RefreshAsync() => _ = RefreshTasksAsync();

    async Task RefreshTasksAsync(string? failedTaskId = null, long failedDetailVersion = 0)
    {
        if (!CanStart()) return;
        var version = ++refreshVersion;
        var capturedId = projectId;
        SetBoardStatus("Refreshing tasks…");
        try
        {
            var loaded = await client.ListTasksAsync(capturedId, lifetime.Token);
            if (!CurrentRefresh(version, capturedId)) return;
            tasks = Sort(loaded);
            var retained = selectedTaskId;
            RenderTasks(retained);
            SetBoardStatus(tasks.Length == 0 ? "This project has no tasks." : $"{tasks.Length} tasks loaded.");
            if (retained is not null && tasks.Any(task => task.Id == retained))
            {
                if (failedTaskId is not null && selectedTaskId == failedTaskId && detailVersion == failedDetailVersion)
                {
                    detailVersion++;
                    taskStatus.Text = "This task is no longer available.";
                }
                else if (failedTaskId is null) await LoadDetailAsync(retained);
            }
            else ShowNoSelection();
        }
        catch (Exception error)
        {
            if (CurrentRefresh(version, capturedId)) HandleBoardError(error);
        }
    }

    void TaskSelected(object? sender, SelectionChangedEventArgs args)
    {
        if (!CanStart() || restoringSelection || sender is not ListBox list) return;
        if (list.SelectedItem is not TaskView task)
        {
            if (selectedTaskId is not null)
            {
                selectedTaskId = null;
                detailVersion++;
                taskStatus.Text = "Select a task to inspect it.";
            }
            return;
        }
        restoringSelection = true;
        foreach (var other in lists.Values)
            if (!ReferenceEquals(other, list) && other.SelectedItem is not null) other.SelectedItem = null;
        restoringSelection = false;
        selectedTaskId = task.Id;
        _ = LoadDetailAsync(task.Id);
    }

    async Task LoadDetailAsync(string taskId)
    {
        if (!CanStart()) return;
        var version = ++detailVersion;
        var capturedProject = projectId;
        var capturedTask = taskId;
        taskStatus.Text = "Loading task details…";
        try
        {
            var detail = await client.GetTaskDetailAsync(capturedTask, lifetime.Token);
            if (!CurrentDetail(version, capturedProject, capturedTask)) return;
            RenderDetail(detail);
        }
        catch (Exception error)
        {
            if (CurrentDetail(version, capturedProject, capturedTask))
            {
                if (error is ApiException { Status: 404 })
                {
                    await RefreshTasksAsync(capturedTask, version);
                    return;
                }
                if (error is ApiException { Status: 403 })
                {
                    HandleBoardError(error);
                    return;
                }
                HandleError(error);
                taskStatus.Text = $"Could not load task details: {error.Message}";
            }
        }
    }

    void RenderTasks(string? retainId)
    {
        restoringSelection = true;
        foreach (var status in Statuses)
        {
            var list = lists[status];
            list.ItemsSource = tasks.Where(task => task.Status == status).ToArray();
            list.SelectedItem = null;
        }
        if (retainId is not null)
        {
            var selected = tasks.FirstOrDefault(task => task.Id == retainId);
            if (selected is not null) lists[selected.Status].SelectedItem = selected;
        }
        restoringSelection = false;
    }

    void RenderDetail(TaskDetail detail)
    {
        var task = detail.Task;
        var lines = new List<string>
        {
            $"#{task.Number} {task.Title}",
            $"Status: {StatusName(task.Status)}",
            $"Assignee: {Person(task.Assignee)}",
            $"Held by: {Person(task.Holder)}",
            string.IsNullOrEmpty(task.Description) ? "Description: (empty)" : $"Description: {task.Description}",
            $"Blockers: {Rows(detail.Deps)}",
            $"Subtasks: {Rows(detail.Subtasks)}",
            $"Comments: {(detail.Comments.Length == 0 ? "none" : string.Join("\n", detail.Comments.Select(comment => $"{Person(comment.Author)}: {comment.Body}")))}"
        };
        taskStatus.Text = string.Join("\n\n", lines);
    }

    void ShowNoSelection()
    {
        selectedTaskId = null;
        detailVersion++;
        taskStatus.Text = "Select a task to inspect it.";
    }

    void HandleError(Exception error)
    {
        if (error is ApiException { Kind: ApiErrorKind.Unauthorized })
        {
            session.ExpireIfCurrent(generation, client);
            return;
        }
        SetBoardStatus($"Could not refresh this project: {error.Message}");
    }

    void HandleBoardError(Exception error)
    {
        if (error is ApiException { Status: 403 or 404 })
        {
            AccessLost?.Invoke(this);
            return;
        }
        HandleError(error);
    }

    bool CanStart() => active && IsCurrent() && !lifetime.IsCancellationRequested;
    bool IsCurrent() => !disposed && session.Generation == generation && ReferenceEquals(session.Client, client) &&
        session.CurrentUser is not null && session.Phase == DesktopPhase.Authenticated;
    bool CurrentRefresh(long version, string capturedProject) => CanStart() && version == refreshVersion && capturedProject == projectId;
    bool CurrentDetail(long version, string capturedProject, string capturedTask) => CanStart() && version == detailVersion &&
        capturedProject == projectId && selectedTaskId == capturedTask;
    void SetBoardStatus(string value) => boardStatus.Text = value;

    Button Button(string text, Action action)
    {
        var button = new Button { Content = text, HorizontalAlignment = HorizontalAlignment.Left, MinWidth = 120 };
        AutomationProperties.SetName(button, text);
        button.Click += (_, _) => { if (CanStart() && button.IsEnabled) action(); };
        return button;
    }

    static TaskView[] Sort(IEnumerable<TaskView> items) => items.OrderBy(task => task.Rank).ThenBy(task => task.Number).ToArray();
    static string Rows(IEnumerable<TaskView> items)
    {
        var rows = items.Select(task => $"#{task.Number} {task.Title}").ToArray();
        return rows.Length == 0 ? "none" : string.Join("; ", rows);
    }
    static string Person(PersonRef? person) => person is null ? "Unassigned" : $"{person.DisplayName} (@{person.Handle})";
    static string StatusName(string status) => status.Replace('_', ' ');
    static TextBlock TaskLabel(TaskView? task)
    {
        var label = new TextBlock
        {
            Text = task is null ? "" : $"#{task.Number}  {task.Title}",
            TextWrapping = Avalonia.Media.TextWrapping.Wrap,
        };
        AutomationProperties.SetName(label, task is null ? "Task" : $"Task {task.Number}: {task.Title}");
        return label;
    }
    static T Named<T>(T control, string name) where T : Control
    {
        AutomationProperties.SetName(control, name);
        return control;
    }
}
