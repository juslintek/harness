using System.Text.Json;

namespace Harness.Core;

public sealed record OrgView(string Id, string Slug, string Name, long CreatedAt);
public sealed record WorkspaceMember(string Id, string OrgId, string UserId, string Role);
public sealed record ProjectView(string Id, string OrgId, string? TeamId, string Key, string Name, string? Repo);
public sealed record OrgWorkspace(OrgView Org, WorkspaceMember Me, ProjectView[] Projects);
public sealed record PersonRef(string Handle, string DisplayName, string Kind);
public sealed record TaskView(
    string Id,
    string OrgId,
    string ProjectId,
    int Number,
    string? ParentId,
    string Title,
    string Description,
    string Status,
    double Rank,
    string? AssigneeId,
    string? HolderId,
    PersonRef? Assignee,
    PersonRef? Holder,
    long? CheckedOutAt,
    int? EstimateMinutes,
    string CreatedBy,
    long CreatedAt,
    long UpdatedAt);
public sealed record CommentView(string Id, string TaskId, string? AuthorId, PersonRef? Author, string Body, long CreatedAt);
public sealed record TaskDetail(TaskView Task, TaskView[] Deps, TaskView[] Subtasks, CommentView[] Comments);

public sealed partial class ApiClient
{
    static readonly string[] TaskStatuses = ["backlog", "todo", "in_progress", "in_review", "done", "blocked", "cancelled"];

    public async Task<OrgView[]> ListOrgsAsync(CancellationToken ct = default)
    {
        using var document = Parse(await SendAsync(HttpMethod.Get, "/api/orgs", null, ct));
        var root = RequireArray(document.RootElement, "organisation list");
        foreach (var org in root.EnumerateArray()) RequireOrg(org);
        return Deserialize<OrgView[]>(document.RootElement);
    }

    public async Task<OrgWorkspace> GetWorkspaceAsync(string slug, CancellationToken ct = default)
    {
        using var document = Parse(await SendAsync(HttpMethod.Get, $"/api/orgs/{Segment(slug)}", null, ct));
        var root = RequireObject(document.RootElement, "organisation workspace");
        var org = RequireProperty(root, "org");
        var member = RequireProperty(root, "me");
        RequireOrg(org);
        RequireProperties(member, "organisation member", ("id", JsonValueKind.String), ("orgId", JsonValueKind.String),
            ("userId", JsonValueKind.String), ("role", JsonValueKind.String));
        var projects = RequireArray(RequireProperty(root, "projects"), "project list");
        foreach (var project in projects.EnumerateArray()) RequireProject(project);
        return new OrgWorkspace(Deserialize<OrgView>(org), Deserialize<WorkspaceMember>(member),
            projects.EnumerateArray().Select(Deserialize<ProjectView>).ToArray());
    }

    public async Task<TaskView[]> ListTasksAsync(string projectId, CancellationToken ct = default)
    {
        using var document = Parse(await SendAsync(HttpMethod.Get,
            $"/api/projects/{Segment(projectId)}/tasks", null, ct));
        var tasks = RequireArray(document.RootElement, "task list");
        foreach (var task in tasks.EnumerateArray()) RequireTask(task);
        return Deserialize<TaskView[]>(document.RootElement);
    }

    public async Task<TaskDetail> GetTaskDetailAsync(string taskId, CancellationToken ct = default)
    {
        using var document = Parse(await SendAsync(HttpMethod.Get, $"/api/tasks/{Segment(taskId)}", null, ct));
        var root = RequireObject(document.RootElement, "task detail");
        RequireTask(RequireProperty(root, "task"));
        foreach (var task in RequireArray(RequireProperty(root, "deps"), "task dependencies").EnumerateArray()) RequireTask(task);
        foreach (var task in RequireArray(RequireProperty(root, "subtasks"), "subtasks").EnumerateArray()) RequireTask(task);
        foreach (var comment in RequireArray(RequireProperty(root, "comments"), "task comments").EnumerateArray())
        {
            RequireProperties(comment, "task comment", ("id", JsonValueKind.String), ("taskId", JsonValueKind.String),
                ("body", JsonValueKind.String), ("createdAt", JsonValueKind.Number));
            RequireNullableString(RequireProperty(comment, "authorId"), "comment author id");
            RequirePersonOrNull(RequireProperty(comment, "author"));
        }
        return Deserialize<TaskDetail>(document.RootElement);
    }

    static string Segment(string value)
    {
        if (string.IsNullOrWhiteSpace(value) || value is "." or ".." || value.Any(c => char.IsControl(c) || c is '/' or '\\'))
            throw new ArgumentException("The identifier must be one non-empty path segment.", nameof(value));
        return Uri.EscapeDataString(value);
    }

    static T Deserialize<T>(JsonElement element)
    {
        try { return element.Deserialize<T>(Json) ?? throw new JsonException("empty response"); }
        catch (JsonException error)
        {
            throw new ApiException(ApiErrorKind.Decoding, $"Unexpected response from the backend: {error.Message}", inner: error);
        }
    }

    static JsonDocument Parse(byte[] data)
    {
        try { return JsonDocument.Parse(data); }
        catch (JsonException error)
        {
            throw new ApiException(ApiErrorKind.Decoding, $"Unexpected response from the backend: {error.Message}", inner: error);
        }
    }

    static JsonElement RequireObject(JsonElement value, string name)
    {
        if (value.ValueKind != JsonValueKind.Object) throw InvalidReply(name);
        return value;
    }

    static JsonElement RequireArray(JsonElement value, string name)
    {
        if (value.ValueKind != JsonValueKind.Array) throw InvalidReply(name);
        return value;
    }

    static JsonElement RequireProperty(JsonElement value, string name)
    {
        if (!value.TryGetProperty(name, out var property)) throw InvalidReply($"missing {name}");
        return property;
    }

    static void RequireProperties(JsonElement value, string name, params (string Name, JsonValueKind Kind)[] properties)
    {
        RequireObject(value, name);
        foreach (var (property, kind) in properties)
            if (!value.TryGetProperty(property, out var item) || item.ValueKind != kind) throw InvalidReply($"invalid {name} field {property}");
    }

    static void RequireOrg(JsonElement value)
    {
        RequireProperties(value, "organisation", ("id", JsonValueKind.String), ("slug", JsonValueKind.String),
            ("name", JsonValueKind.String), ("createdAt", JsonValueKind.Number));
    }

    static void RequireProject(JsonElement value)
    {
        RequireProperties(value, "project", ("id", JsonValueKind.String), ("orgId", JsonValueKind.String),
            ("key", JsonValueKind.String), ("name", JsonValueKind.String));
        RequireNullableString(RequireProperty(value, "teamId"), "project team id");
        RequireNullableString(RequireProperty(value, "repo"), "project repository");
    }

    static void RequireTask(JsonElement value)
    {
        RequireProperties(value, "task", ("id", JsonValueKind.String), ("orgId", JsonValueKind.String),
            ("projectId", JsonValueKind.String), ("number", JsonValueKind.Number), ("title", JsonValueKind.String),
            ("description", JsonValueKind.String), ("status", JsonValueKind.String), ("rank", JsonValueKind.Number),
            ("createdBy", JsonValueKind.String), ("createdAt", JsonValueKind.Number), ("updatedAt", JsonValueKind.Number));
        var status = RequireProperty(value, "status").GetString();
        if (!TaskStatuses.Contains(status, StringComparer.Ordinal)) throw InvalidReply("task status");
        foreach (var key in new[] { "parentId", "assigneeId", "holderId" }) RequireNullableString(RequireProperty(value, key), key);
        foreach (var key in new[] { "checkedOutAt", "estimateMinutes" }) RequireNullableNumber(RequireProperty(value, key), key);
        RequirePersonOrNull(RequireProperty(value, "assignee"));
        RequirePersonOrNull(RequireProperty(value, "holder"));
    }

    static void RequirePersonOrNull(JsonElement value)
    {
        if (value.ValueKind == JsonValueKind.Null) return;
        RequireProperties(value, "person", ("handle", JsonValueKind.String), ("displayName", JsonValueKind.String),
            ("kind", JsonValueKind.String));
    }

    static void RequireNullableString(JsonElement value, string name)
    {
        if (value.ValueKind is not (JsonValueKind.String or JsonValueKind.Null)) throw InvalidReply(name);
    }

    static void RequireNullableNumber(JsonElement value, string name)
    {
        if (value.ValueKind is not (JsonValueKind.Number or JsonValueKind.Null)) throw InvalidReply(name);
    }

    static ApiException InvalidReply(string detail) => new(ApiErrorKind.Decoding,
        $"Unexpected response from the backend: invalid {detail}.");
}
