using System.Text.Json;

namespace Harness.Core;

public sealed record ChatChannel(string Id, string OrgId, string Kind, string Name, string? TeamId, string? ProjectId, long CreatedAt, int Unread);
public sealed record ChatPerson(string Handle, string DisplayName, string Kind);
public sealed record ChatMessage(string Id, string ChannelId, string? ThreadRootId, string? AuthorId, ChatPerson? Author,
    string Body, long CreatedAt, long? EditedAt, int ReplyCount, string[] Mentions, string[] TaskIds);
public sealed record ChatMember(string Id, string Kind, string Handle, string DisplayName, string? OrgName = null);

public sealed partial class ApiClient
{
    static T ChatDecode<T>(byte[] data)
    {
        try
        {
            using var document = JsonDocument.Parse(data);
            var root = document.RootElement;
            void ValidateStringArray(JsonElement value, string name)
            {
                foreach (var item in RequireArray(value, name).EnumerateArray())
                    if (item.ValueKind != JsonValueKind.String) throw InvalidReply($"invalid {name}");
            }
            void ValidateChannel(JsonElement channel)
            {
                RequireProperties(channel, "chat channel", ("id", JsonValueKind.String), ("orgId", JsonValueKind.String),
                    ("kind", JsonValueKind.String), ("name", JsonValueKind.String), ("createdAt", JsonValueKind.Number),
                    ("unread", JsonValueKind.Number));
                RequireNullableString(RequireProperty(channel, "teamId"), "chat channel teamId");
                RequireNullableString(RequireProperty(channel, "projectId"), "chat channel projectId");
            }
            void ValidateMessage(JsonElement message)
            {
                RequireProperties(message, "chat message", ("id", JsonValueKind.String), ("channelId", JsonValueKind.String),
                    ("body", JsonValueKind.String), ("createdAt", JsonValueKind.Number), ("replyCount", JsonValueKind.Number));
                RequireNullableString(RequireProperty(message, "threadRootId"), "chat message threadRootId");
                RequireNullableString(RequireProperty(message, "authorId"), "chat message authorId");
                var author = RequireProperty(message, "author");
                if (author.ValueKind != JsonValueKind.Null)
                    RequireProperties(author, "chat message author", ("handle", JsonValueKind.String),
                        ("displayName", JsonValueKind.String), ("kind", JsonValueKind.String));
                RequireNullableNumber(RequireProperty(message, "editedAt"), "chat message editedAt");
                ValidateStringArray(RequireProperty(message, "mentions"), "chat message mentions");
                ValidateStringArray(RequireProperty(message, "taskIds"), "chat message taskIds");
            }
            if (typeof(T) == typeof(ChatChannel[]))
            {
                foreach (var value in RequireArray(root, "chat channel list").EnumerateArray()) ValidateChannel(value);
            }
            else if (typeof(T) == typeof(ChatChannel)) ValidateChannel(RequireObject(root, "chat channel"));
            else if (typeof(T) == typeof(ChatMessage[]))
            {
                foreach (var value in RequireArray(root, "chat message list").EnumerateArray()) ValidateMessage(value);
            }
            else if (typeof(T) == typeof(ChatMessage)) ValidateMessage(RequireObject(root, "chat message"));
            else if (typeof(T) == typeof(ChatMember[]))
            {
                foreach (var member in RequireArray(root, "chat member list").EnumerateArray())
                {
                    RequireProperties(member, "chat member", ("id", JsonValueKind.String), ("kind", JsonValueKind.String),
                        ("handle", JsonValueKind.String), ("displayName", JsonValueKind.String));
                    if (member.TryGetProperty("orgName", out var orgName)) RequireNullableString(orgName, "chat member orgName");
                }
            }
        }
        catch (JsonException error)
        {
            throw new ApiException(ApiErrorKind.Decoding, $"Unexpected response from the backend: {error.Message}", inner: error);
        }
        return Decode<T>(data);
    }

    public async Task<ChatChannel[]> ListChatChannelsAsync(string orgSlug, CancellationToken ct = default) =>
        ChatDecode<ChatChannel[]>(await SendAsync(HttpMethod.Get, $"/api/orgs/{Segment(orgSlug)}/channels", null, ct));

    public async Task<ChatMessage[]> ListChatMessagesAsync(string channelId, string? before = null,
        string? threadRootId = null, int limit = 50, CancellationToken ct = default)
    {
        if (limit is < 1 or > 200) throw new ArgumentOutOfRangeException(nameof(limit));
        var query = $"?limit={limit}";
        if (before is not null) query += $"&before={Uri.EscapeDataString(before)}";
        if (threadRootId is not null) query += $"&thread={Segment(threadRootId)}";
        return ChatDecode<ChatMessage[]>(await SendAsync(HttpMethod.Get,
            $"/api/channels/{Segment(channelId)}/messages{query}", null, ct));
    }

    public async Task<ChatMessage> PostChatMessageAsync(string channelId, string body, string? threadRootId = null,
        CancellationToken ct = default)
    {
        var payload = new Dictionary<string, object?> { ["body"] = body };
        if (threadRootId is not null) payload["threadRootId"] = threadRootId;
        return ChatDecode<ChatMessage>(await SendAsync(HttpMethod.Post,
            $"/api/channels/{Segment(channelId)}/messages", payload, ct));
    }

    public async Task<ChatMessage> EditChatMessageAsync(string channelId, string messageId, string body,
        CancellationToken ct = default) => ChatDecode<ChatMessage>(await SendAsync(HttpMethod.Patch,
            $"/api/channels/{Segment(channelId)}/messages/{Segment(messageId)}", new { body }, ct));

    public async Task<ChatMember[]> ListChatMembersAsync(string channelId, CancellationToken ct = default) =>
        ChatDecode<ChatMember[]>(await SendAsync(HttpMethod.Get, $"/api/channels/{Segment(channelId)}/members", null, ct));

    public async Task MarkChatReadAsync(string channelId, CancellationToken ct = default) =>
        await SendAsync(HttpMethod.Post, $"/api/channels/{Segment(channelId)}/read", new { }, ct);

    public async Task<ChatChannel> CreateChatGroupAsync(string orgSlug, string name, string[] memberIds,
        CancellationToken ct = default) => ChatDecode<ChatChannel>(await SendAsync(HttpMethod.Post,
            $"/api/orgs/{Segment(orgSlug)}/groups", new { name, memberIds }, ct));

    public async Task<ChatChannel> OpenChatDmAsync(string orgSlug, string memberId, CancellationToken ct = default) =>
        ChatDecode<ChatChannel>(await SendAsync(HttpMethod.Post, $"/api/orgs/{Segment(orgSlug)}/dms", new { memberId }, ct));
}
