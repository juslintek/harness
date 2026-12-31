using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Controls.Templates;
using System.Globalization;
using System.Text;
using Harness.Core;

namespace Harness.Desktop;

public sealed class BoardView : UserControl, IDisposable
{
    static readonly string[] Statuses = ["backlog", "todo", "in_progress", "in_review", "done", "blocked", "cancelled"];
    readonly DesktopSession session;
    readonly ApiClient client;
    readonly long generation;
    readonly string orgId;
    readonly string projectId;
    readonly ProjectOperationState operationState;
    CancellationTokenSource lifetime = new();
    readonly StackPanel root = new() { Spacing = 10 };
    readonly StackPanel columns = new() { Orientation = Orientation.Horizontal, Spacing = 10 };
    readonly StackPanel inspector = new() { Spacing = 6, Margin = new Avalonia.Thickness(0, 8, 0, 0) };
    readonly StackPanel editorHost = new() { Spacing = 6, Margin = new Avalonia.Thickness(0, 8, 0, 0) };
    readonly TextBlock boardStatus = Named(new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Board status");
    readonly TextBlock taskStatus = Named(new TextBlock { Text = "Select a task to inspect it.", TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Task inspector");
    readonly TextBlock actionStatus = Named(new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Task action status");
    readonly TextBox newTitle = Named(new TextBox { PlaceholderText = "Task title" }, "New task title");
    readonly TextBox commentDraft = Named(new TextBox { PlaceholderText = "Comment", AcceptsReturn = true, MinHeight = 60 }, "Task comment draft");
    readonly ComboBox moveStatus = Named(new ComboBox { MinWidth = 160 }, "Move task status");
    readonly ComboBox moveBefore = Named(new ComboBox { MinWidth = 160 }, "Move before task number");
    readonly TextBox dependencyNumber = Named(new TextBox { PlaceholderText = "Task number" }, "Dependency task number");
    readonly Button createTaskButton;
    readonly Button createSubtaskButton;
    readonly Button moveButton;
    readonly Button commentButton;
    readonly Button takeButton;
    readonly Button releaseButton;
    readonly Button addDependencyButton;
    readonly Button removeDependencyButton;
    readonly Dictionary<string, ListBox> lists = new(StringComparer.Ordinal);
    TaskView[] tasks;
    long refreshVersion;
    long detailVersion;
    string? selectedTaskId;
    TaskView? selectedTask;
    TaskEditor? taskEditor;
    long selectionVersion;
    long commentDraftVersion;
    long scopeVersion;
    bool active;
    bool disposed;
    bool restoringSelection;
    bool hasActivated;
    bool detailAccessRecheck;
    bool accessRecheckPending;
    public event Action<BoardView>? AccessLost;
    public event Action<BoardView>? RefreshRequested;
    public string ProjectId => projectId;

    internal BoardView(DesktopSession session, ApiClient client, long generation, string orgId, string projectId, TaskView[] tasks,
        ProjectOperationState operationState)
    {
        this.session = session;
        this.client = client;
        this.generation = generation;
        this.orgId = orgId;
        this.projectId = projectId;
        this.operationState = operationState;
        operationState.Changed += OperationStateChanged;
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
        inspector.Children.Add(editorHost);
        var creation = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        creation.Children.Add(newTitle);
        createTaskButton = Button("Create task", CreateTask);
        createSubtaskButton = Button("Create subtask", CreateSubtask);
        creation.Children.Add(createTaskButton);
        creation.Children.Add(createSubtaskButton);
        inspector.Children.Add(creation);
        var movement = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        moveStatus.ItemsSource = Statuses;
        moveStatus.SelectedItem = Statuses[0];
        moveStatus.SelectionChanged += (_, _) => UpdateMovePositions();
        movement.Children.Add(moveStatus);
        moveBefore.ItemsSource = Array.Empty<TaskView>();
        moveBefore.ItemTemplate = new FuncDataTemplate<TaskView>((task, _) => new TextBlock { Text = task is null ? "" : $"#{task.Number}" });
        movement.Children.Add(moveBefore);
        moveButton = Button("Move task", MoveTask);
        movement.Children.Add(moveButton);
        inspector.Children.Add(movement);
        var comment = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        comment.Children.Add(commentDraft);
        commentButton = Button("Add comment", AddComment);
        comment.Children.Add(commentButton);
        inspector.Children.Add(comment);
        var checkout = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        takeButton = Button("Take task", TakeTask);
        releaseButton = Button("Let go", ReleaseTask);
        checkout.Children.Add(takeButton);
        checkout.Children.Add(releaseButton);
        inspector.Children.Add(checkout);
        var dependency = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        dependency.Children.Add(dependencyNumber);
        addDependencyButton = Button("Add blocker", () => ChangeDependency(add: true));
        removeDependencyButton = Button("Remove blocker", () => ChangeDependency(add: false));
        dependency.Children.Add(addDependencyButton);
        dependency.Children.Add(removeDependencyButton);
        inspector.Children.Add(dependency);
        inspector.Children.Add(actionStatus);
        root.Children.Add(inspector);
        commentDraft.TextChanged += (_, _) => commentDraftVersion++;
        Content = root;
        RenderTasks(null);
        if (operationState.IsAccessQuarantined(projectId)) BeginAccessRecheck();
    }

    public void Activate()
    {
        if (active || disposed || !IsCurrent()) return;
        active = true;
        scopeVersion++;
        UpdateActionControls();
        if (hasActivated || operationState.IsAccessQuarantined(projectId) || operationState.ConfirmedRevision(projectId) is not null ||
            operationState.UncertainFor(projectId).Count > 0) RefreshAsync();
        else hasActivated = true;
    }

    public void BeginAccessRecheck()
    {
        accessRecheckPending = true;
        columns.IsVisible = false;
        inspector.IsVisible = false;
        SetBoardStatus("Checking project access…");
        UpdateActionControls();
    }

    public void ConfirmAccessRechecked()
    {
        accessRecheckPending = false;
        columns.IsVisible = true;
        inspector.IsVisible = true;
        UpdateActionControls();
    }

    public void RefreshOperationControls() => UpdateActionControls();

    void OperationStateChanged(string changedProject)
    {
        if (changedProject != projectId || disposed) return;
        if (operationState.IsAccessQuarantined(projectId)) BeginAccessRecheck();
        UpdateActionControls();
        if (active && (operationState.ConfirmedFor(projectId).Count > 0 ||
            operationState.UncertainFor(projectId).Count > 0)) RefreshRequested?.Invoke(this);
    }

    public void Deactivate()
    {
        if (!active) return;
        active = false;
        scopeVersion++;
        selectionVersion++;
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
        scopeVersion++;
        selectionVersion++;
        refreshVersion++;
        detailVersion++;
        ClearTaskEditor();
        lifetime.Cancel();
        lifetime.Dispose();
        foreach (var list in lists.Values) list.SelectionChanged -= TaskSelected;
        operationState.Changed -= OperationStateChanged;
    }

    void RefreshAsync() => RefreshRequested?.Invoke(this);

    public async Task<bool> RefreshFromWorkspaceAsync()
    {
        if (!CanStart()) return false;
        return await RefreshTasksAsync();
    }

    async Task<bool> RefreshTasksAsync(string? failedTaskId = null, long failedDetailVersion = 0)
    {
        if (!CanStart()) return false;
        var version = ++refreshVersion;
        var capturedId = projectId;
        var uncertainAtStart = operationState.UncertainFor(capturedId);
        var confirmedTargetsAtStart = operationState.ConfirmedFor(capturedId);
        var confirmedAtStart = operationState.ConfirmedRevision(capturedId);
        SetBoardStatus("Refreshing tasks…");
        try
        {
            var loaded = await client.ListTasksAsync(capturedId, lifetime.Token);
            if (!CurrentRefresh(version, capturedId)) return false;
            tasks = Sort(loaded);
            var retained = selectedTaskId;
            RenderTasks(retained);
            SetBoardStatus(tasks.Length == 0 ? "This project has no tasks." : $"{tasks.Length} tasks loaded.");
            var refreshComplete = true;
            if (retained is not null && tasks.Any(task => task.Id == retained))
            {
                if (failedTaskId is not null && selectedTaskId == failedTaskId && detailVersion == failedDetailVersion)
                {
                    detailVersion++;
                    taskStatus.Text = "This task is no longer available.";
                }
                else if (failedTaskId is null) refreshComplete = await LoadDetailAsync(retained);
            }
            else ShowNoSelection();
            await RecheckUncertainWritesAsync(version, capturedId, uncertainAtStart);
            if (refreshComplete && CurrentRefresh(version, capturedId))
                refreshComplete = await InspectConfirmedWritesAsync(version, capturedId, confirmedTargetsAtStart);
            if (refreshComplete && CurrentRefresh(version, capturedId) && confirmedAtStart is { } confirmedRevision)
                operationState.ClearConfirmed(capturedId, confirmedRevision);
            else if (operationState.ConfirmedRevision(capturedId) is not null && CurrentRefresh(version, capturedId))
                SetBoardStatus("Write confirmed, but the task detail refresh failed. Refresh to retry the read.");
            return refreshComplete && CurrentRefresh(version, capturedId);
        }
        catch (Exception error)
        {
            if (ExpireSessionIfUnauthorized(error)) return false;
            if (CurrentRefresh(version, capturedId))
            {
                HandleBoardError(error);
            }
            return false;
        }
    }

    void TaskSelected(object? sender, SelectionChangedEventArgs args)
    {
        if (!CanStart() || restoringSelection || sender is not ListBox list) return;
        if (list.SelectedItem is not TaskView task)
        {
            if (selectedTaskId is not null)
            {
                ClearTaskEditor();
                selectedTaskId = null;
                selectedTask = null;
                detailVersion++;
                selectionVersion++;
                commentDraft.Text = "";
                actionStatus.Text = "";
                taskStatus.Text = "Select a task to inspect it.";
                UpdateActionControls();
                RefreshMoveChoices();
            }
            return;
        }
        if (selectedTaskId != task.Id) ClearTaskEditor();
        restoringSelection = true;
        foreach (var other in lists.Values)
            if (!ReferenceEquals(other, list) && other.SelectedItem is not null) other.SelectedItem = null;
        restoringSelection = false;
        selectedTaskId = task.Id;
        selectedTask = task;
        selectionVersion++;
        commentDraft.Text = "";
        actionStatus.Text = "";
        UpdateActionControls();
        RefreshMoveChoices();
        _ = LoadDetailAsync(task.Id);
    }

    async Task<bool> LoadDetailAsync(string taskId)
    {
        if (!CanStart()) return false;
        var version = ++detailVersion;
        var uncertaintyAtStart = operationState.UncertainFor(projectId).TryGetValue(taskId, out var currentUncertainty) ? currentUncertainty : (long?)null;
        var capturedSelection = selectionVersion;
        var capturedProject = projectId;
        var capturedTask = taskId;
        var editorRead = taskEditor is { } editor && editor.TaskId == taskId ? editor.BeginServerRead() : 0;
        taskStatus.Text = "Loading task details…";
        try
        {
            var detail = await client.GetTaskDetailAsync(capturedTask, lifetime.Token);
            if (!CurrentDetail(version, capturedProject, capturedTask) || capturedSelection != selectionVersion) return false;
            detailAccessRecheck = false;
            RenderDetail(detail, editorRead);
            if (uncertaintyAtStart is { } uncertainRevision &&
                operationState.UncertainFor(projectId).TryGetValue(capturedTask, out var latestRevision) && latestRevision == uncertainRevision)
            {
                operationState.ClearUncertain(projectId, capturedTask, uncertainRevision);
                UpdateActionControls();
            }
            return true;
        }
        catch (Exception error)
        {
            if (ExpireSessionIfUnauthorized(error)) return false;
            if (CurrentDetail(version, capturedProject, capturedTask) && capturedSelection == selectionVersion)
            {
                if (error is ApiException { Status: 404 })
                {
                    await RefreshTasksAsync(capturedTask, version);
                    return false;
                }
                if (error is ApiException { Status: 403 })
                {
                    if (!detailAccessRecheck)
                    {
                        detailAccessRecheck = true;
                        operationState.QuarantineAccess(projectId);
                        BeginAccessRecheck();
                        taskStatus.Text = "Task access was refused. Rechecking workspace access…";
                        RefreshRequested?.Invoke(this);
                    }
                    else taskStatus.Text = "Task details are unavailable after workspace access was rechecked.";
                    return false;
                }
                HandleError(error);
                taskStatus.Text = $"Could not load task details: {error.Message}";
                return false;
            }
            return false;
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
            selectedTask = selected;
        }
        restoringSelection = false;
        UpdateActionControls();
        RefreshMoveChoices(preserveDestination: true);
    }

    void RenderDetail(TaskDetail detail, long editorRead)
    {
        var task = detail.Task;
        selectedTask = task;
        UpdateActionControls();
        RefreshMoveChoices(preserveDestination: true);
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
        if (taskEditor is { } currentEditor && currentEditor.TaskId == task.Id)
            currentEditor.UpdateFromServer(detail, editorRead);
        else
        {
            ClearTaskEditor();
            var editor = new TaskEditor(detail, editorRead, client, IsCurrentEditor, ExpireEditorSession);
            taskEditor = editor;
            editor.SaveRequested += SaveTaskFields;
            editorHost.Children.Add(editor);
        }
        UpdateActionControls();
    }

    void ShowNoSelection()
    {
        ClearTaskEditor();
        if (selectedTaskId is not null)
        {
            selectedTaskId = null;
            selectedTask = null;
            detailVersion++;
            selectionVersion++;
            commentDraft.Text = "";
            actionStatus.Text = "";
        }
        taskStatus.Text = "Select a task to inspect it.";
        UpdateActionControls();
        RefreshMoveChoices();
    }

    void CreateTask()
    {
        var title = newTitle.Text?.Trim() ?? "";
        if (CodePointCount(title) is < 1 or > 200)
        {
            actionStatus.Text = "Task title must contain 1–200 characters.";
            return;
        }
        _ = RunWriteAsync("Task created.", null, (snapshot, token) => client.CreateTaskAsync(snapshot.ProjectId, title, ct: token));
    }

    void CreateSubtask()
    {
        var title = newTitle.Text?.Trim() ?? "";
        if (CodePointCount(title) is < 1 or > 200)
        {
            actionStatus.Text = "Task title must contain 1–200 characters.";
            return;
        }
        if (selectedTaskId is not { } parentId)
        {
            actionStatus.Text = "Select a parent task before creating a subtask.";
            return;
        }
        _ = RunWriteAsync("Subtask created.", parentId, (snapshot, token) => client.CreateTaskAsync(snapshot.ProjectId, title, parentId, token));
    }

    void MoveTask()
    {
        if (selectedTaskId is not { } taskId || moveStatus.SelectedItem is not string status)
        {
            actionStatus.Text = "Select a task and destination status.";
            return;
        }
        var before = moveBefore.SelectedItem as TaskView;
        _ = RunWriteAsync("Task moved.", taskId, (snapshot, token) => client.MoveTaskAsync(taskId, status,
            before is not null && before.Id != taskId ? before.Id : null, token));
    }

    void AddComment()
    {
        if (selectedTaskId is not { } taskId)
        {
            actionStatus.Text = "Select a task before adding a comment.";
            return;
        }
        var originalDraft = commentDraft.Text ?? "";
        var body = originalDraft.Trim();
        if (CodePointCount(body) is < 1 or > 8000)
        {
            actionStatus.Text = "Comment must contain 1–8,000 characters.";
            return;
        }
        _ = RunWriteAsync("Comment added.", taskId, async (snapshot, token) =>
        {
            await client.AddCommentAsync(taskId, body, token);
        }, clearComment: true, submittedComment: originalDraft, submittedCommentVersion: commentDraftVersion);
    }

    void TakeTask()
    {
        if (selectedTaskId is not { } taskId) return;
        _ = RunWriteAsync("Task taken.", taskId, async (snapshot, token) => { await client.CheckoutTaskAsync(taskId, token); });
    }

    void ReleaseTask()
    {
        if (selectedTaskId is not { } taskId) return;
        _ = RunWriteAsync("Task released.", taskId, async (snapshot, token) => { await client.ReleaseTaskAsync(taskId, token); });
    }

    void ChangeDependency(bool add)
    {
        if (selectedTaskId is not { } taskId ||
            !double.TryParse(dependencyNumber.Text, NumberStyles.None, CultureInfo.InvariantCulture, out var number) ||
            number < 1 || Math.Truncate(number) != number)
        {
            actionStatus.Text = "Enter a task number from this board.";
            return;
        }
        var dependency = tasks.FirstOrDefault(task => task.Number == number);
        if (dependency is null)
        {
            actionStatus.Text = $"Task #{number} is not on this board.";
            return;
        }
        if (dependency.Id == taskId)
        {
            actionStatus.Text = "A task cannot block itself.";
            return;
        }
        _ = RunWriteAsync(add ? "Blocker added." : "Blocker removed.", taskId, async (snapshot, token) =>
        {
            await client.SetDependencyAsync(taskId, dependency.Id, add, token);
        });
    }

    void ClearTaskEditor()
    {
        if (taskEditor is { } editor) editor.SaveRequested -= SaveTaskFields;
        taskEditor = null;
        editorHost.Children.Clear();
    }

    bool IsCurrentEditor(TaskEditor editor) => CanStart() && ReferenceEquals(taskEditor, editor) &&
        selectedTaskId == editor.TaskId && editor.TaskId.Length > 0;

    void ExpireEditorSession(Exception error)
    {
        if (error is ApiException { Kind: ApiErrorKind.Unauthorized }) session.ExpireIfCurrent(generation, client);
    }

    void SaveTaskFields(TaskEditor editor)
    {
        if (!IsCurrentEditor(editor) || !editor.TryGetSubmission(out var submission)) return;
        editor.SetSaving(true);
        _ = RunWriteAsync("Task fields saved.", submission.TaskId,
            async (_, token) => { await client.UpdateTaskAsync(submission.TaskId, submission.BaseHash,
                submission.Title, submission.Description, submission.EstimateMinutes, submission.AssigneeId, token); },
            onSuccess: () => editor.WriteConfirmed(submission),
            onStaleEdit: async error =>
            {
                if (IsCurrentEditor(editor)) await editor.LoadConflictAsync();
            },
            onFailure: error =>
            {
                if (IsCurrentEditor(editor)) editor.SetSaveFailure(WriteError(error));
            },
            editor: editor);
    }

    async Task RunWriteAsync(string success, string? operationTaskId, Func<WriteSnapshot, CancellationToken, Task> write,
        bool clearComment = false, string? submittedComment = null, long submittedCommentVersion = 0,
        Action? onSuccess = null, Func<ApiException, Task>? onStaleEdit = null, Action<Exception>? onFailure = null,
        TaskEditor? editor = null)
    {
        if (!CanStart() || accessRecheckPending) return;
        var snapshot = new WriteSnapshot(client, generation, orgId, projectId, selectedTaskId, scopeVersion, selectionVersion);
        var target = operationTaskId ?? "";
        if (operationState.IsBusy(projectId, target) || operationState.IsUncertain(projectId, target) ||
            operationState.IsConfirmedPending(projectId, target))
        {
            actionStatus.Text = operationState.IsUncertain(projectId, target)
                ? "The previous write result is unknown. Refresh and inspect the server state before trying again."
                : operationState.IsConfirmedPending(projectId, target)
                    ? "The write is confirmed; refresh and inspect the server state before trying again."
                    : "A task action is already running.";
            return;
        }
        if (!operationState.TryBeginWrite(projectId, target, out var writeId)) return;
        UpdateActionControls();
        actionStatus.Text = "Saving task action…";
        try
        {
            await write(snapshot, operationState.OperationToken);
            if (IsSameSession(snapshot) && operationState.IsAlive)
            {
                if (CurrentWrite(snapshot)) onSuccess?.Invoke();
                operationState.MarkConfirmed(snapshot.ProjectId, target);
                if (CurrentWrite(snapshot))
                {
                    actionStatus.Text = success;
                    if (clearComment && commentDraftVersion == submittedCommentVersion && commentDraft.Text == submittedComment)
                        commentDraft.Text = "";
                }
                if (CurrentProjectScope(snapshot)) RefreshRequested?.Invoke(this);
            }
        }
        catch (Exception error)
        {
            var unauthorized = error is ApiException { Kind: ApiErrorKind.Unauthorized };
            if (unauthorized) session.ExpireIfCurrent(generation, client);
            if (IsSameSession(snapshot) && error is ApiException { Status: 404 })
                operationState.QuarantineAccess(snapshot.ProjectId);
            if (IsSameSession(snapshot) && IsAmbiguousWriteError(error)) operationState.MarkUncertain(snapshot.ProjectId, target);
            if (!CurrentProjectScope(snapshot)) return;
            if (CurrentWrite(snapshot) && error is ApiException { Status: 409, Code: "stale_edit" } staleEdit && onStaleEdit is not null)
            {
                editor?.ConflictDetected();
                await onStaleEdit(staleEdit);
            }
            if (error is ApiException { Status: 404 })
            {
                BeginAccessRecheck();
            }
            if (CurrentWrite(snapshot)) actionStatus.Text = WriteError(error);
            if (CurrentWrite(snapshot) && error is not ApiException { Status: 409, Code: "stale_edit" })
                onFailure?.Invoke(error);
            if (!unauthorized) RefreshRequested?.Invoke(this);
        }
        finally
        {
            operationState.FinishWrite(snapshot.ProjectId, target, writeId);
            editor?.SetSaving(false);
            UpdateActionControls();
        }
    }

    string WriteError(Exception error)
    {
        if (error is ApiException { Kind: ApiErrorKind.Transport or ApiErrorKind.Decoding } || IsAmbiguousWriteError(error))
            return "The write result is unknown. Refresh the board and inspect the task before resubmitting.";
        if (error is ApiException { Status: 403, Error: "step_up_required" })
            return "This action needs passkey confirmation. Open Account, choose Verify identity in browser, then return to the board and retry this action.";
        if (error is ApiException { Status: 403, HolderId: not null } checkout)
            return checkout.HolderId.Length == 0
                ? "The server refused this action because the task is not currently held. Refreshing task state."
                : $"The server refused this action because the task is held by {checkout.HolderId}. Refreshing task state.";
        if (error is ApiException { Status: 403 })
            return "This account can read the board but does not have permission to change it.";
        if (error is ApiException { Status: 409 } conflict)
        {
            var openTasks = conflict.Open.Length == 0 ? "" :
                $" Open {(conflict.Reason == "children_open" ? "child" : "blocker")} tasks: {string.Join(", ", conflict.Open.Select(number => $"#{number}"))}.";
            var holder = conflict.HolderId is null ? "" : conflict.HolderId.Length == 0
                ? " The task is no longer held."
                : $" Current holder: {conflict.HolderId}.";
            return $"The server refused this action: {conflict.Reason ?? conflict.Error ?? conflict.Message}.{openTasks}{holder}";
        }
        return $"The server refused this action: {error.Message}";
    }

    void UpdateActionControls()
    {
        var selected = selectedTaskId is not null;
        var taskBusy = selectedTaskId is { } taskId && operationState.IsBusy(projectId, taskId);
        var targetUncertain = selectedTaskId is { } selectedId && (operationState.IsUncertain(projectId, selectedId) ||
            operationState.IsConfirmedPending(projectId, selectedId));
        var canWrite = CanStart() && !accessRecheckPending;
        createTaskButton.IsEnabled = canWrite && !operationState.IsBusy(projectId, "") &&
            !operationState.IsUncertain(projectId, "") && !operationState.IsConfirmedPending(projectId, "");
        createSubtaskButton.IsEnabled = canWrite && selected && !taskBusy && !targetUncertain;
        moveButton.IsEnabled = canWrite && selected && !taskBusy && !targetUncertain;
        commentButton.IsEnabled = canWrite && selected && !taskBusy && !targetUncertain;
        takeButton.IsEnabled = canWrite && selected && !taskBusy && !targetUncertain;
        releaseButton.IsEnabled = canWrite && selected && !taskBusy && !targetUncertain;
        addDependencyButton.IsEnabled = canWrite && selected && !taskBusy && !targetUncertain;
        removeDependencyButton.IsEnabled = canWrite && selected && !taskBusy && !targetUncertain;
        taskEditor?.SetWriteBlocked(!canWrite || selectedTaskId is not { } editorTask ||
            operationState.IsBusy(projectId, editorTask) || operationState.IsUncertain(projectId, editorTask) ||
            operationState.IsConfirmedPending(projectId, editorTask));
    }

    void RefreshMoveChoices(bool preserveDestination = false)
    {
        var priorStatus = moveStatus.SelectedItem as string;
        moveStatus.SelectedItem = preserveDestination && priorStatus is not null
            ? priorStatus
            : selectedTask?.Status ?? Statuses[0];
        UpdateMovePositions();
    }

    void UpdateMovePositions()
    {
        var targetStatus = moveStatus.SelectedItem as string;
        var candidates = tasks.Where(task => task.Id != selectedTaskId && task.Status == targetStatus).ToArray();
        var selectedId = (moveBefore.SelectedItem as TaskView)?.Id;
        moveBefore.ItemsSource = candidates;
        moveBefore.SelectedItem = selectedId is null ? null : candidates.FirstOrDefault(task => task.Id == selectedId);
        moveBefore.PlaceholderText = "At end of column";
    }

    async Task RecheckUncertainWritesAsync(long version, string capturedProject, IReadOnlyDictionary<string, long> uncertainAtStart)
    {
        if (!CurrentRefresh(version, capturedProject)) return;
        foreach (var pair in uncertainAtStart)
        {
            var target = pair.Key;
            if (!operationState.UncertainFor(capturedProject).TryGetValue(target, out var latestRevision) || latestRevision != pair.Value) continue;
            if (target.Length == 0 || !tasks.Any(task => task.Id == target))
            {
                operationState.ClearUncertain(capturedProject, target, pair.Value);
                continue;
            }
            try
            {
                await client.GetTaskDetailAsync(target, lifetime.Token);
                if (!CurrentRefresh(version, capturedProject)) return;
                operationState.ClearUncertain(capturedProject, target, pair.Value);
            }
            catch (ApiException error) when (error.Status == 404)
            {
                if (!CurrentRefresh(version, capturedProject)) return;
                operationState.ClearUncertain(capturedProject, target, pair.Value);
            }
            catch (Exception error)
            {
                if (ExpireSessionIfUnauthorized(error)) return;
                if (!CurrentRefresh(version, capturedProject)) return;
                SetBoardStatus($"Write result unknown; the server inspection failed: {error.Message}. Refresh to retry the read.");
                if (error is ApiException { Status: 403 }) RefreshRequested?.Invoke(this);
                return;
            }
        }
        UpdateActionControls();
    }

    async Task<bool> InspectConfirmedWritesAsync(long version, string capturedProject,
        IReadOnlyDictionary<string, long> confirmedAtStart)
    {
        foreach (var pair in confirmedAtStart)
        {
            if (!operationState.ConfirmedFor(capturedProject).TryGetValue(pair.Key, out var current) || current != pair.Value)
                continue;
            if (pair.Key.Length == 0 || !tasks.Any(task => task.Id == pair.Key))
            {
                operationState.ClearConfirmedTarget(capturedProject, pair.Key, pair.Value);
                continue;
            }
            try
            {
                await client.GetTaskDetailAsync(pair.Key, lifetime.Token);
                if (!CurrentRefresh(version, capturedProject)) return false;
                operationState.ClearConfirmedTarget(capturedProject, pair.Key, pair.Value);
            }
            catch (Exception error)
            {
                if (ExpireSessionIfUnauthorized(error)) return false;
                if (!CurrentRefresh(version, capturedProject)) return false;
                SetBoardStatus($"Write confirmed, but the task detail refresh failed: {error.Message}. Refresh to retry the read.");
                return false;
            }
        }
        return true;
    }

    static bool IsAmbiguousWriteError(Exception error) => error is ApiException api
        ? api.Kind is ApiErrorKind.Transport or ApiErrorKind.Decoding ||
          api.Kind == ApiErrorKind.Server && api.Status is not (400 or 401 or 403 or 404 or 409 or 422 or 501)
        : true;

    bool CurrentWrite(WriteSnapshot snapshot) => CanStart() && snapshot.Generation == generation &&
        ReferenceEquals(snapshot.Client, client) && snapshot.OrgId == orgId && snapshot.ProjectId == projectId &&
        snapshot.ScopeVersion == scopeVersion && snapshot.SelectionVersion == selectionVersion && snapshot.TaskId == selectedTaskId;

    bool CurrentProjectScope(WriteSnapshot snapshot) => CanStart() && snapshot.Generation == generation &&
        ReferenceEquals(snapshot.Client, client) && snapshot.OrgId == orgId && snapshot.ProjectId == projectId &&
        snapshot.ScopeVersion == scopeVersion;

    bool IsSameSession(WriteSnapshot snapshot) => snapshot.Generation == generation &&
        ReferenceEquals(snapshot.Client, client) && session.Generation == generation &&
        ReferenceEquals(session.Client, client) && session.CurrentUser is not null && session.Phase == DesktopPhase.Authenticated;

    bool ExpireSessionIfUnauthorized(Exception error)
    {
        if (error is not ApiException { Kind: ApiErrorKind.Unauthorized }) return false;
        session.ExpireIfCurrent(generation, client);
        return true;
    }

    public void SetRefreshFailure(Exception error)
    {
        if (CanStart()) SetBoardStatus(operationState.ConfirmedRevision(projectId) is not null
            ? $"Write confirmed, but the refresh failed: {error.Message}. Refresh to retry the read."
            : $"Could not refresh this project: {error.Message}");
    }

    sealed record WriteSnapshot(ApiClient Client, long Generation, string OrgId, string ProjectId, string? TaskId,
        long ScopeVersion, long SelectionVersion);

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
        if (error is ApiException { Kind: ApiErrorKind.Unauthorized })
        {
            HandleError(error);
            return;
        }
        if (operationState.ConfirmedRevision(projectId) is not null)
        {
            SetBoardStatus($"Write confirmed, but the refresh failed: {error.Message}. Refresh to retry the read.");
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
    static int CodePointCount(string value) => value.EnumerateRunes().Count();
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
