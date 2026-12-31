using System.Text.Json;
using System.Net.WebSockets;
using System.Runtime.CompilerServices;

namespace Harness.Core;

public sealed record ChatChange(string ChannelId, string? MessageId, string? ThreadRootId);
public sealed record OrgView(string Id, string Slug, string Name, long CreatedAt);
public sealed record WorkspaceMember(string Id, string OrgId, string UserId, string Role);
public sealed record ProjectView(string Id, string OrgId, string? TeamId, string Key, string Name, string? Repo);
public sealed record OrgWorkspace(OrgView Org, WorkspaceMember Me, ProjectView[] Projects);
public sealed record PersonRef(string Handle, string DisplayName, string Kind);
public sealed record ProjectMemberView(string Id, string Handle, string DisplayName, string Kind, string OrgName);
public sealed record TaskView(
    string Id,
    string OrgId,
    string ProjectId,
    double Number,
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
public sealed record TaskDetail(TaskView Task, TaskView[] Deps, TaskView[] Subtasks, CommentView[] Comments,
    string? EditHash = null);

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
        var editHash = root.TryGetProperty("editHash", out var hash) && hash.ValueKind == JsonValueKind.String
            ? hash.GetString()
            : null;
        return new TaskDetail(Deserialize<TaskView>(RequireProperty(root, "task")),
            RequireArray(RequireProperty(root, "deps"), "task dependencies").EnumerateArray().Select(Deserialize<TaskView>).ToArray(),
            RequireArray(RequireProperty(root, "subtasks"), "subtasks").EnumerateArray().Select(Deserialize<TaskView>).ToArray(),
            RequireArray(RequireProperty(root, "comments"), "task comments").EnumerateArray().Select(Deserialize<CommentView>).ToArray(),
            editHash);
    }

    public async Task<ProjectMemberView[]> ListProjectWritersAsync(string projectId, CancellationToken ct = default)
    {
        using var document = Parse(await SendAsync(HttpMethod.Get,
            $"/api/projects/{Segment(projectId)}/members", null, ct));
        var members = RequireArray(document.RootElement, "project writers");
        foreach (var member in members.EnumerateArray())
            RequireProperties(member, "project writer", ("id", JsonValueKind.String), ("handle", JsonValueKind.String),
                ("displayName", JsonValueKind.String), ("kind", JsonValueKind.String), ("orgName", JsonValueKind.String));
        return Deserialize<ProjectMemberView[]>(members);
    }

    public async Task<TaskView> UpdateTaskAsync(string taskId, string baseHash, string title, string description,
        int? estimateMinutes, string? assigneeId, CancellationToken ct = default)
    {
        if (baseHash.Length != 64 || baseHash.Any(character => character is not (>= '0' and <= '9' or >= 'a' and <= 'f')))
            throw new ArgumentException("The edit hash must be 64 lowercase hexadecimal characters.", nameof(baseHash));
        var body = new Dictionary<string, object?>
        {
            ["baseHash"] = baseHash,
            ["title"] = title,
            ["description"] = description,
            ["estimateMinutes"] = estimateMinutes,
            ["assigneeId"] = assigneeId,
        };
        using var document = Parse(await SendAsync(HttpMethod.Patch, $"/api/tasks/{Segment(taskId)}", body, ct));
        RequireTask(document.RootElement);
        return Deserialize<TaskView>(document.RootElement);
    }

    public async Task<TaskView> CreateTaskAsync(string projectId, string title, string? parentId = null,
        CancellationToken ct = default)
    {
        var body = new Dictionary<string, object?> { ["title"] = title };
        if (parentId is not null) body["parentId"] = parentId;
        using var document = Parse(await SendAsync(HttpMethod.Post, $"/api/projects/{Segment(projectId)}/tasks", body, ct));
        RequireTask(document.RootElement);
        return Deserialize<TaskView>(document.RootElement);
    }

    public async Task<TaskView> MoveTaskAsync(string taskId, string to, string? beforeId = null,
        CancellationToken ct = default)
    {
        var body = new Dictionary<string, object?> { ["to"] = to };
        if (beforeId is not null) body["beforeId"] = beforeId;
        using var document = Parse(await SendAsync(HttpMethod.Post, $"/api/tasks/{Segment(taskId)}/move", body, ct));
        RequireTask(document.RootElement);
        return Deserialize<TaskView>(document.RootElement);
    }

    public async Task<TaskView> CheckoutTaskAsync(string taskId, CancellationToken ct = default)
    {
        using var document = Parse(await SendAsync(HttpMethod.Post, $"/api/tasks/{Segment(taskId)}/checkout", null, ct));
        RequireTask(document.RootElement);
        return Deserialize<TaskView>(document.RootElement);
    }

    public async Task<TaskView> ReleaseTaskAsync(string taskId, CancellationToken ct = default)
    {
        using var document = Parse(await SendAsync(HttpMethod.Post, $"/api/tasks/{Segment(taskId)}/release", null, ct));
        RequireTask(document.RootElement);
        return Deserialize<TaskView>(document.RootElement);
    }

    public async Task<CommentView> AddCommentAsync(string taskId, string body, CancellationToken ct = default)
    {
        using var document = Parse(await SendAsync(HttpMethod.Post, $"/api/tasks/{Segment(taskId)}/comments", new { body }, ct));
        var root = RequireObject(document.RootElement, "task comment");
        RequireProperties(root, "task comment", ("id", JsonValueKind.String), ("taskId", JsonValueKind.String),
            ("body", JsonValueKind.String), ("createdAt", JsonValueKind.Number));
        RequireNullableString(RequireProperty(root, "authorId"), "comment author id");
        RequirePersonOrNull(RequireProperty(root, "author"));
        return Deserialize<CommentView>(root);
    }

    public async Task SetDependencyAsync(string taskId, string dependsOn, bool add, CancellationToken ct = default)
    {
        var method = add ? HttpMethod.Post : HttpMethod.Delete;
        using var document = Parse(await SendAsync(method, $"/api/tasks/{Segment(taskId)}/deps", new { dependsOn }, ct));
        var root = RequireObject(document.RootElement, "dependency acknowledgement");
        if (RequireProperty(root, "ok").ValueKind != JsonValueKind.True) throw InvalidReply("dependency acknowledgement");
    }

    public async IAsyncEnumerable<string?> WatchOrgTasksAsync(string orgId, string projectId,
        [EnumeratorCancellation] CancellationToken ct = default)
    {
        Segment(orgId);
        Segment(projectId);
        using var socket = await ConnectOrgSocketAsync(orgId, ct);

        yield return null;
        while (socket.State == WebSocketState.Open && !ct.IsCancellationRequested)
        {
            TaskRealtimeRead next;
            try { next = await ReadTaskRealtimeAsync(socket, projectId, ct); }
            catch (WebSocketException error) when (!ct.IsCancellationRequested)
            {
                throw ApiException.Transport("the realtime connection was lost", error);
            }
            if (next.Closed)
            {
                if (next.RecheckAccess)
                {
                    await MeAsync(ct);
                    var orgs = await ListOrgsAsync(ct);
                    if (!orgs.Any(org => org.Id == orgId))
                        throw new ApiException(ApiErrorKind.Forbidden, "Organisation access ended.", 403, error: "forbidden");
                    await ListTasksAsync(projectId, ct);
                }
                throw ApiException.Transport("the realtime server closed the connection");
            }
            if (next.TaskId is not null) yield return next.TaskId;
        }
    }

    public async IAsyncEnumerable<string?> WatchOrgChatAsync(string orgId, string orgSlug, string? selectedChannelId,
        [EnumeratorCancellation] CancellationToken ct = default)
    {
        await foreach (var change in WatchOrgChatChangesAsync(orgId, orgSlug, selectedChannelId, ct))
            yield return change?.ChannelId;
    }

    public async IAsyncEnumerable<ChatChange?> WatchOrgChatChangesAsync(string orgId, string orgSlug, string? selectedChannelId,
        [EnumeratorCancellation] CancellationToken ct = default)
    {
        Segment(orgId);
        using var socket = await ConnectOrgSocketAsync(orgId, ct);
        yield return null;
        while (socket.State == WebSocketState.Open && !ct.IsCancellationRequested)
        {
            RealtimeFrame frame;
            try { frame = await ReadRealtimeFrameAsync(socket, ct); }
            catch (WebSocketException error) when (!ct.IsCancellationRequested) { throw ApiException.Transport("the realtime connection was lost", error); }
            if (frame.Closed)
            {
                await MeAsync(ct);
                var orgs = await ListOrgsAsync(ct);
                if (!orgs.Any(org => org.Id == orgId)) throw new ApiException(ApiErrorKind.Forbidden, "Organisation access ended.", 403, error: "forbidden");
                var channels = await ListChatChannelsAsync(orgSlug, ct);
                if (selectedChannelId is not null && !channels.Any(channel => channel.Id == selectedChannelId))
                    throw new ApiException(ApiErrorKind.Forbidden, "Chat access ended.", 403, error: "forbidden");
                throw ApiException.Transport("the realtime server closed the connection");
            }
            if (!frame.Text) continue;
            using var document = Parse(frame.Payload);
            var root = RequireObject(document.RootElement, "chat realtime message");
            if (root.TryGetProperty("type", out var type) && type.ValueKind == JsonValueKind.String && type.GetString() == "chat" &&
                root.TryGetProperty("channelId", out var id) && id.ValueKind == JsonValueKind.String)
                yield return new ChatChange(id.GetString()!,
                    root.TryGetProperty("messageId", out var message) && message.ValueKind == JsonValueKind.String ? message.GetString() : null,
                    root.TryGetProperty("threadRootId", out var thread) && thread.ValueKind == JsonValueKind.String ? thread.GetString() : null);
        }
    }

    async Task<ClientWebSocket> ConnectOrgSocketAsync(string orgId, CancellationToken ct)
    {
        var origin = new Uri(Origin);
        var endpoint = new UriBuilder(origin)
        {
            Scheme = origin.Scheme == Uri.UriSchemeHttps ? "wss" : "ws",
            Path = "/ws",
            Query = $"topic={Uri.EscapeDataString($"org:{orgId}")}",
        }.Uri;
        var socket = new ClientWebSocket();
        socket.Options.SetRequestHeader("Origin", Origin);
        socket.Options.CollectHttpResponseDetails = true;
        try { await socket.ConnectAsync(endpoint, realtimeTransport, ct); return socket; }
        catch (WebSocketException error)
        {
            var status = socket.HttpStatusCode is { } responseStatus ? (int)responseStatus : (int?)null;
            socket.Dispose();
            if (ct.IsCancellationRequested) throw new OperationCanceledException(ct);
            if (status == 401) throw new ApiException(ApiErrorKind.Unauthorized, "The realtime session was rejected.", status, inner: error);
            if (status == 403) throw new ApiException(ApiErrorKind.Forbidden, "Realtime access was denied.", status, error: "forbidden", inner: error);
            throw ApiException.Transport("the realtime connection could not be opened", error);
        }
    }

    readonly record struct RealtimeFrame(bool Closed, bool Text, byte[] Payload);

    static async Task<RealtimeFrame> ReadRealtimeFrameAsync(ClientWebSocket socket, CancellationToken ct)
    {
        var buffer = new byte[4096];
        using var message = new MemoryStream();
        WebSocketReceiveResult frame;
        do
        {
            frame = await socket.ReceiveAsync(new ArraySegment<byte>(buffer), ct);
            if (frame.MessageType == WebSocketMessageType.Close) return new RealtimeFrame(true, false, []);
            if (message.Length + frame.Count > 65536) throw new InvalidDataException("The realtime message exceeded 64 KiB.");
            message.Write(buffer, 0, frame.Count);
        } while (!frame.EndOfMessage);
        return new RealtimeFrame(false, frame.MessageType == WebSocketMessageType.Text, message.ToArray());
    }

    readonly record struct TaskRealtimeRead(bool Closed, bool RecheckAccess, string? TaskId);

    static async Task<TaskRealtimeRead> ReadTaskRealtimeAsync(ClientWebSocket socket, string projectId, CancellationToken ct)
    {
        var frame = await ReadRealtimeFrameAsync(socket, ct);
        if (frame.Closed) return new TaskRealtimeRead(true, socket.CloseStatus == (WebSocketCloseStatus)4401, null);
        if (!frame.Text) return default;
        using var document = Parse(frame.Payload);
        var root = RequireObject(document.RootElement, "realtime message");
        if (!root.TryGetProperty("type", out var type) || type.ValueKind != JsonValueKind.String || type.GetString() != "task")
            return default;
        if (!root.TryGetProperty("projectId", out var eventProject) || eventProject.ValueKind != JsonValueKind.String ||
            !root.TryGetProperty("taskId", out var eventTask) || eventTask.ValueKind != JsonValueKind.String)
            throw InvalidReply("task realtime message");
        return eventProject.GetString() == projectId
            ? new TaskRealtimeRead(false, false, eventTask.GetString())
            : default;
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
        RequireFiniteNumber(RequireProperty(value, "number"), "task number");
        RequireFiniteNumber(RequireProperty(value, "rank"), "task rank");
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

    static void RequireFiniteNumber(JsonElement value, string name)
    {
        if (value.ValueKind != JsonValueKind.Number || !value.TryGetDouble(out var number) || !double.IsFinite(number))
            throw InvalidReply(name);
    }

    static ApiException InvalidReply(string detail) => new(ApiErrorKind.Decoding,
        $"Unexpected response from the backend: invalid {detail}.");
}
