using System.Globalization;
using System.Text;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Controls.Templates;
using Avalonia.Layout;
using Harness.Core;

namespace Harness.Desktop;

internal sealed class TaskEditor : UserControl
{
    readonly ApiClient client;
    readonly Func<TaskEditor, bool> isCurrent;
    readonly Action<Exception> expireSession;
    readonly StackPanel root = new() { Spacing = 6 };
    readonly TextBox title = Named(new TextBox(), "Edit task title");
    readonly TextBox description = Named(new TextBox { AcceptsReturn = true, MinHeight = 80, TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Edit task description");
    readonly TextBox estimate = Named(new TextBox { PlaceholderText = "Minutes or blank" }, "Edit task estimate minutes");
    readonly ComboBox assignee = Named(new ComboBox { MinWidth = 220 }, "Edit task assignee");
    readonly TextBlock status = Named(new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Task editor status");
    readonly TextBlock serverVersion = Named(new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Task edit conflict server version");
    readonly Button save;
    readonly Button retryWriters;
    readonly Button reloadServer;
    readonly Button reapplyDraft;
    TaskDetail? latest;
    TaskDetail? conflict;
    string baseHash = "";
    string baselineTitle = "";
    string baselineDescription = "";
    int? baselineEstimate;
    string baselineEstimateText = "";
    string observedTitle = "";
    string observedDescription = "";
    string observedEstimate = "";
    string? baselineAssigneeId;
    string? draftAssigneeId;
    long draftVersion;
    long cleanDraftVersion;
    long? submittedVersion;
    TaskEditSubmission? submitted;
    long submittedAfterReadSequence;
    long readSequence;
    long appliedReadSequence;
    bool saving;
    bool settingFields;
    bool writersLoaded;
    bool writersLoading;
    bool writeBlocked;
    bool conflictUnresolved;
    bool latestHasValidHash;
    ProjectMemberView[] writers = [];

    public string TaskId { get; }
    public long DraftVersion => draftVersion;
    public event Action<TaskEditor>? SaveRequested;

    public TaskEditor(TaskDetail detail, long readToken, ApiClient client, Func<TaskEditor, bool> isCurrent,
        Action<Exception> expireSession)
    {
        TaskId = detail.Task.Id;
        this.client = client;
        this.isCurrent = isCurrent;
        this.expireSession = expireSession;
        readSequence = readToken;
        appliedReadSequence = readToken;
        title.PropertyChanged += DraftPropertyChanged;
        description.PropertyChanged += DraftPropertyChanged;
        estimate.PropertyChanged += DraftPropertyChanged;
        assignee.PropertyChanged += DraftPropertyChanged;
        assignee.ItemTemplate = new FuncDataTemplate<AssigneeOption>((option, _) => new TextBlock { Text = option is null ? "None" : option.Label });
        save = Button("Save task fields", () => SaveRequested?.Invoke(this));
        retryWriters = Button("Retry assignee list", () => _ = LoadWritersAsync());
        reloadServer = Button("Reload server version", ReloadServerVersion);
        reapplyDraft = Button("Reapply my draft", ReapplyDraft);
        root.Children.Add(new TextBlock { Text = "Edit task fields", FontSize = 16, FontWeight = Avalonia.Media.FontWeight.SemiBold });
        root.Children.Add(title);
        root.Children.Add(description);
        root.Children.Add(estimate);
        root.Children.Add(assignee);
        root.Children.Add(save);
        root.Children.Add(retryWriters);
        root.Children.Add(status);
        root.Children.Add(serverVersion);
        var conflictActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        conflictActions.Children.Add(reloadServer);
        conflictActions.Children.Add(reapplyDraft);
        root.Children.Add(conflictActions);
        Content = root;
        SetFromServer(detail);
        _ = LoadWritersAsync();
    }

    public bool TryGetSubmission(out TaskEditSubmission submission)
    {
        var parsedEstimate = ParseEstimate();
        if (!IsValidHash(baseHash) || !TitleValid(title.Text) || !DescriptionValid(description.Text) ||
            !EstimateValid(estimate.Text, parsedEstimate))
        {
            submission = default!;
            UpdateControls();
            return false;
        }
        submission = new TaskEditSubmission(TaskId, baseHash, title.Text!.Trim(), description.Text ?? "",
            parsedEstimate, draftAssigneeId, draftVersion);
        return true;
    }

    public void SetSaving(bool value)
    {
        saving = value;
        if (!value) UpdateControls();
        else save.IsEnabled = false;
    }

    public void SetWriteBlocked(bool value)
    {
        writeBlocked = value;
        UpdateControls();
    }

    public long BeginServerRead() => ++readSequence;

    public void ConflictDetected()
    {
        readSequence++;
        conflictUnresolved = true;
        conflict = null;
        serverVersion.Text = "";
        reloadServer.IsVisible = false;
        reapplyDraft.IsVisible = false;
        status.Text = "The task changed on the server. Loading its current version…";
        UpdateControls();
    }

    public void WriteConfirmed(TaskEditSubmission submission)
    {
        submittedVersion = submission.DraftVersion;
        submitted = submission;
        submittedAfterReadSequence = readSequence;
        status.Text = "Task fields saved. Refreshing the server version…";
    }

    public void SetSaveFailure(string message) => status.Text = message;

    public async Task LoadConflictAsync()
    {
        var readToken = BeginServerRead();
        status.Text = "The task changed on the server. Loading its current version…";
        try
        {
            var current = await client.GetTaskDetailAsync(TaskId);
            if (!isCurrent(this) || readToken != readSequence) return;
            UpdateFromServer(current, readToken);
        }
        catch (Exception error)
        {
            expireSession(error);
            if (!isCurrent(this) || readToken != readSequence) return;
            status.Text = $"The task changed, but its current version could not be loaded: {error.Message}. Retry by refreshing; no save was retried.";
        }
        UpdateControls();
    }

    public void UpdateFromServer(TaskDetail detail, long readToken)
    {
        if (detail.Task.Id != TaskId || readToken != readSequence || readToken <= appliedReadSequence) return;
        appliedReadSequence = readToken;
        latest = detail;
        var hashWasValid = latestHasValidHash;
        latestHasValidHash = IsValidHash(detail.EditHash);
        if (conflictUnresolved)
        {
            conflict = detail;
            serverVersion.Text = DescribeServerVersion(detail);
            reloadServer.IsVisible = true;
            reapplyDraft.IsVisible = true;
            status.Text = ConflictStatus;
            UpdateControls();
            return;
        }
        if (submittedVersion is not null && readToken > submittedAfterReadSequence)
        {
            var matches = submitted is { } sent && DraftMatches(sent, detail);
            var unchangedSinceSubmit = draftVersion == submittedVersion;
            submittedVersion = null;
            submitted = null;
            if (unchangedSinceSubmit)
            {
                SetFromServer(detail);
                status.Text = !latestHasValidHash ? CompatibilityMessage :
                    matches ? "Task fields saved." : "Save confirmed; a different server version was loaded.";
            }
            else
            {
                status.Text = !latestHasValidHash ? CompatibilityMessage : "Save confirmed. Your newer draft is still here.";
                UpdateControls();
            }
            return;
        }
        if (IsDirty)
        {
            if (!hashWasValid && latestHasValidHash && !IsValidHash(baseHash))
            {
                conflictUnresolved = true;
                conflict = detail;
                serverVersion.Text = DescribeServerVersion(detail);
                reloadServer.IsVisible = true;
                reapplyDraft.IsVisible = true;
                status.Text = ConflictStatus;
                UpdateControls();
                return;
            }
            if (!latestHasValidHash) status.Text = CompatibilityMessage;
            else if (!hashWasValid && status.Text == CompatibilityMessage)
                status.Text = "Task edit hash loaded. Your draft is still here.";
            UpdateControls();
            return;
        }
        SetFromServer(detail);
    }

    async Task LoadWritersAsync()
    {
        if (writersLoading) return;
        writersLoading = true;
        UpdateControls();
        try
        {
            var loaded = await client.ListProjectWritersAsync(latest?.Task.ProjectId ?? "");
            if (!isCurrent(this)) return;
            writers = loaded;
            writersLoaded = true;
            RefreshAssignees();
            if (!HasCriticalStatus) status.Text = "Assignee list loaded.";
        }
        catch (Exception error)
        {
            expireSession(error);
            if (!isCurrent(this)) return;
            if (!HasCriticalStatus) status.Text = $"Could not load assignees: {error.Message}. Your draft is unchanged.";
        }
        finally
        {
            writersLoading = false;
            if (isCurrent(this)) UpdateControls();
        }
    }

    void SetFromServer(TaskDetail detail)
    {
        latest = detail;
        conflict = null;
        conflictUnresolved = false;
        baseHash = detail.EditHash ?? "";
        latestHasValidHash = IsValidHash(detail.EditHash);
        baselineTitle = detail.Task.Title;
        baselineDescription = detail.Task.Description;
        baselineEstimate = detail.Task.EstimateMinutes;
        baselineEstimateText = baselineEstimate?.ToString(CultureInfo.InvariantCulture) ?? "";
        baselineAssigneeId = detail.Task.AssigneeId;
        draftAssigneeId = baselineAssigneeId;
        settingFields = true;
        title.Text = baselineTitle;
        description.Text = baselineDescription;
        estimate.Text = baselineEstimateText;
        settingFields = false;
        SynchronizeObservedDraft();
        cleanDraftVersion = draftVersion;
        RefreshAssignees(useServerAssignee: true);
        serverVersion.Text = "";
        reloadServer.IsVisible = false;
        reapplyDraft.IsVisible = false;
        if (!latestHasValidHash) status.Text = CompatibilityMessage;
        else status.Text = "Task fields loaded from the server.";
        UpdateControls();
    }

    void RefreshAssignees(bool useServerAssignee = false)
    {
        var options = new List<AssigneeOption> { new(null, "None") };
        options.AddRange(writers.Select(writer => new AssigneeOption(writer.Id,
            $"{writer.DisplayName} (@{writer.Handle}) · {writer.OrgName}")));
        var current = latest?.Task;
        if (current?.AssigneeId is { } assignedId && options.All(option => option.Id != assignedId))
        {
            var person = current.Assignee;
            options.Add(new AssigneeOption(assignedId, person is null ? $"Current assignee ({assignedId})" :
                $"Current assignee: {person.DisplayName} (@{person.Handle})"));
        }
        var selectedId = useServerAssignee ? baselineAssigneeId : draftAssigneeId;
        settingFields = true;
        assignee.ItemsSource = options;
        assignee.SelectedIndex = options.FindIndex(option => option.Id == selectedId);
        settingFields = false;
    }

    void DraftPropertyChanged(object? sender, Avalonia.AvaloniaPropertyChangedEventArgs args)
    {
        if (settingFields) return;
        var changed = false;
        if (ReferenceEquals(sender, assignee))
        {
            var selectedId = (assignee.SelectedItem as AssigneeOption)?.Id;
            if (draftAssigneeId == selectedId) return;
            draftAssigneeId = selectedId;
            changed = true;
        }
        else
        {
            var currentTitle = title.Text ?? "";
            var currentDescription = description.Text ?? "";
            var currentEstimate = estimate.Text ?? "";
            changed = currentTitle != observedTitle || currentDescription != observedDescription || currentEstimate != observedEstimate;
            if (!changed) return;
            observedTitle = currentTitle;
            observedDescription = currentDescription;
            observedEstimate = currentEstimate;
        }
        if (!changed) return;
        draftVersion++;
        UpdateControls();
    }

    void SynchronizeObservedDraft()
    {
        observedTitle = title.Text ?? "";
        observedDescription = description.Text ?? "";
        observedEstimate = estimate.Text ?? "";
    }

    void ReloadServerVersion()
    {
        if (conflict is not { } current) return;
        SetFromServer(current);
        status.Text = latestHasValidHash ? "Loaded the current server version; the previous draft was discarded." : CompatibilityMessage;
    }

    void ReapplyDraft()
    {
        if (conflict is null || !latestHasValidHash || conflict.EditHash is not { } freshHash || !IsValidHash(freshHash)) return;
        var current = conflict;
        baselineTitle = current.Task.Title;
        baselineDescription = current.Task.Description;
        baselineEstimate = current.Task.EstimateMinutes;
        baselineEstimateText = baselineEstimate?.ToString(CultureInfo.InvariantCulture) ?? "";
        baselineAssigneeId = current.Task.AssigneeId;
        if (DraftMatchesCurrentVersion(current)) cleanDraftVersion = draftVersion;
        latest = current;
        baseHash = freshHash;
        conflict = null;
        conflictUnresolved = false;
        serverVersion.Text = "";
        reloadServer.IsVisible = false;
        reapplyDraft.IsVisible = false;
        status.Text = "Draft kept against the reviewed server version. Save explicitly to try again.";
        RefreshAssignees();
        UpdateControls();
    }

    int? ParseEstimate()
    {
        var value = estimate.Text?.Trim() ?? "";
        if (value.Length == 0) return null;
        return int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out var minutes) ? minutes : null;
    }

    bool IsDirty => draftVersion != cleanDraftVersion || title.Text != baselineTitle || description.Text != baselineDescription ||
        (estimate.Text ?? "") != baselineEstimateText || draftAssigneeId != baselineAssigneeId;

    bool DraftMatchesCurrentVersion(TaskDetail detail) => title.Text == detail.Task.Title &&
        description.Text == detail.Task.Description && (estimate.Text ?? "") ==
            (detail.Task.EstimateMinutes?.ToString(CultureInfo.InvariantCulture) ?? "") &&
        draftAssigneeId == detail.Task.AssigneeId;

    static bool DraftMatches(TaskEditSubmission draft, TaskDetail detail) => draft.Title == detail.Task.Title &&
        draft.Description == detail.Task.Description && draft.EstimateMinutes == detail.Task.EstimateMinutes &&
        draft.AssigneeId == detail.Task.AssigneeId;

    bool HasCriticalStatus => conflictUnresolved || !latestHasValidHash || submittedVersion is not null;

    string ConflictStatus => latestHasValidHash
        ? "Review the server version, then reload it or explicitly reapply your draft."
        : "The task changed on the server. Its current version is shown, but this backend does not provide a valid task edit hash, so Save and Reapply are disabled. Reload will discard your draft.";

    const string CompatibilityMessage = "This backend does not provide a task edit hash. Saving is disabled until it supports safe edits.";

    void UpdateControls()
    {
        if (!settingFields && draftAssigneeId is not null && assignee.SelectedItem is not AssigneeOption)
        {
            var retainedIndex = assignee.Items.Cast<object>().Select((item, index) => (item, index))
                .Where(candidate => candidate.item is AssigneeOption option && option.Id == draftAssigneeId)
                .Select(candidate => candidate.index).DefaultIfEmpty(-1).First();
            if (retainedIndex >= 0)
            {
                settingFields = true;
                assignee.SelectedIndex = retainedIndex;
                settingFields = false;
            }
        }
        retryWriters.IsVisible = !writersLoaded;
        retryWriters.IsEnabled = !writersLoading && !saving;
        save.IsEnabled = !saving && !writeBlocked && !conflictUnresolved && latestHasValidHash && isCurrent(this) && IsValidHash(baseHash) && IsDirty &&
            TitleValid(title.Text) && DescriptionValid(description.Text) && EstimateValid(estimate.Text, ParseEstimate());
        reapplyDraft.IsEnabled = conflict is not null && latestHasValidHash;
        reloadServer.IsEnabled = conflict is not null;
        if (!latestHasValidHash && string.IsNullOrEmpty(status.Text)) status.Text = CompatibilityMessage;
    }

    static bool TitleValid(string? value)
    {
        var trimmed = value?.Trim() ?? "";
        var count = CodePointCount(trimmed);
        return count is >= 1 and <= 200;
    }

    static bool DescriptionValid(string? value) => CodePointCount(value ?? "") <= 20000;
    static bool EstimateValid(string? text, int? parsed) => string.IsNullOrWhiteSpace(text) || parsed is >= 0 and <= 525600;
    static int CodePointCount(string value) => value.EnumerateRunes().Count();
    static bool IsValidHash(string? value) => value is { Length: 64 } && value.All(character =>
        character is >= '0' and <= '9' or >= 'a' and <= 'f');

    static string DescribeServerVersion(TaskDetail detail)
    {
        var task = detail.Task;
        return $"Current server version\nTitle: {task.Title}\nDescription: {task.Description}\nEstimate minutes: {task.EstimateMinutes?.ToString(CultureInfo.InvariantCulture) ?? "(blank)"}\nAssignee: {task.Assignee?.DisplayName ?? (task.AssigneeId ?? "None")}";
    }

    Button Button(string label, Action action)
    {
        var button = new Button { Content = label, HorizontalAlignment = HorizontalAlignment.Left, MinWidth = 150 };
        AutomationProperties.SetName(button, label);
        button.Click += (_, _) => { if (isCurrent(this) && button.IsEnabled) action(); };
        return button;
    }

    static T Named<T>(T control, string name) where T : Control
    {
        AutomationProperties.SetName(control, name);
        return control;
    }

    sealed record AssigneeOption(string? Id, string Label);
}

internal sealed record TaskEditSubmission(string TaskId, string BaseHash, string Title, string Description,
    int? EstimateMinutes, string? AssigneeId, long DraftVersion);
