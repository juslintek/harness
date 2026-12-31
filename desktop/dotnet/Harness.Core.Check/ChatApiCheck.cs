using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Harness.Core;

static class ChatApiCheck
{
    static readonly string UnicodeEditBody = string.Concat(Enumerable.Repeat("🙂", 5000));
    static readonly string[] Responses =
    [
        "{\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":[],\"taskIds\":[]}",
        "{\"id\":null,\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":[],\"taskIds\":[]}",
        "{\"id\":\"m\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"taskIds\":[]}",
        "{\"id\":\"m\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":null,\"taskIds\":[]}",
        "{\"id\":\"m\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":\"wrong\",\"taskIds\":[]}",
        "{\"id\":\"m\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":[]}",
        "{\"id\":\"m\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":[],\"taskIds\":null}",
        "{\"id\":\"m\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":{\"handle\":\"h\",\"kind\":\"human\"},\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":[],\"taskIds\":[]}",
        "{\"orgId\":\"o\",\"kind\":\"group\",\"name\":\"g\",\"teamId\":null,\"projectId\":null,\"createdAt\":1,\"unread\":0}",
        "{\"id\":null,\"orgId\":\"o\",\"kind\":\"group\",\"name\":\"g\",\"teamId\":null,\"projectId\":null,\"createdAt\":1,\"unread\":0}",
        "{\"orgId\":\"o\",\"kind\":\"dm\",\"name\":\"d\",\"teamId\":null,\"projectId\":null,\"createdAt\":1,\"unread\":0}",
        "{\"id\":null,\"orgId\":\"o\",\"kind\":\"dm\",\"name\":\"d\",\"teamId\":null,\"projectId\":null,\"createdAt\":1,\"unread\":0}",
        "[{\"orgId\":\"o\",\"kind\":\"group\",\"name\":\"g\",\"teamId\":null,\"projectId\":null,\"createdAt\":1,\"unread\":0}]",
        "[{\"id\":\"m\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":[]}]",
        "[{\"kind\":\"human\",\"handle\":\"h\",\"displayName\":\"H\"}]",
        "{\"id\":\"m\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":null,\"author\":null,\"body\":\"x\",\"createdAt\":1,\"editedAt\":null,\"replyCount\":0,\"mentions\":[],\"taskIds\":[],\"futureField\":true}",
        "{\"id\":\"g\",\"orgId\":\"o\",\"kind\":\"group\",\"name\":\"g\",\"teamId\":null,\"projectId\":null,\"createdAt\":1,\"unread\":0}",
        "[{\"id\":\"u\",\"kind\":\"human\",\"handle\":\"h\",\"displayName\":\"H\"}]",
        "{\"id\":\"root\",\"channelId\":\"c\",\"threadRootId\":null,\"authorId\":\"u\",\"author\":null,\"body\":\"root edit\",\"createdAt\":1,\"editedAt\":2,\"replyCount\":1,\"mentions\":[],\"taskIds\":[]}".Replace("root edit", UnicodeEditBody),
        "{\"id\":\"reply\",\"channelId\":\"c\",\"threadRootId\":\"root\",\"authorId\":\"u\",\"author\":null,\"body\":\"reply edit\",\"createdAt\":1,\"editedAt\":2,\"replyCount\":0,\"mentions\":[],\"taskIds\":[]}",
        "{\"error\":\"forbidden\"}",
    ];

    public static async Task Run()
    {
        using var portProbe = new TcpListener(IPAddress.Loopback, 0);
        portProbe.Start();
        var port = ((IPEndPoint)portProbe.LocalEndpoint).Port;
        portProbe.Stop();
        using var listener = new HttpListener();
        listener.Prefixes.Add($"http://127.0.0.1:{port}/");
        listener.Start();
        var served = 0;
        var fixture = Task.Run(async () =>
        {
            foreach (var responseBody in Responses)
            {
                var context = await listener.GetContextAsync();
                var requestNumber = Interlocked.Increment(ref served);
                if (requestNumber > Responses.Length - 3)
                {
                    var messageId = requestNumber == Responses.Length - 2 ? "root" : "reply";
                    Expect(context.Request.HttpMethod == "PATCH" && context.Request.Url!.AbsolutePath == $"/api/channels/c/messages/{messageId}",
                        "chat edit did not PATCH the original message path");
                    using var payload = await JsonDocument.ParseAsync(context.Request.InputStream);
                    Expect(payload.RootElement.EnumerateObject().Count() == 1 &&
                        payload.RootElement.GetProperty("body").GetString() == (messageId == "root" ? UnicodeEditBody : "reply edit"),
                        "chat edit changed identity or thread fields in its payload");
                }
                context.Response.StatusCode = requestNumber == Responses.Length ? 403 : 200;
                context.Response.ContentType = "application/json";
                var bytes = Encoding.UTF8.GetBytes(responseBody);
                context.Response.ContentLength64 = bytes.Length;
                await context.Response.OutputStream.WriteAsync(bytes);
                context.Response.Close();
            }
        });

        using var client = new ApiClient($"http://127.0.0.1:{port}");
        await ExpectInvalidPath(() => client.PostChatMessageAsync("..", "x"), "dot segment");
        await ExpectInvalidPath(() => client.PostChatMessageAsync("bad/id", "x"), "slash segment");
        await ExpectInvalidPath(() => client.EditChatMessageAsync("c", "bad/id", "x"), "edit message slash segment");
        await ExpectInvalidPath(() => client.EditChatMessageAsync("..", "m", "x"), "edit channel dot segment");
        using var canceled = new CancellationTokenSource();
        canceled.Cancel();
        try { await client.EditChatMessageAsync("c", "root", "never sent", canceled.Token); throw new Exception("canceled edit succeeded"); }
        catch (OperationCanceledException) when (canceled.IsCancellationRequested) { }
        Expect(served == 0, "invalid path reached fixture");

        await ExpectDecoding(() => client.EditChatMessageAsync("c", "m", "x"), "malformed edit response");
        for (var index = 1; index < 8; index++)
            await ExpectDecoding(() => client.PostChatMessageAsync("channel", "x"), $"malformed response {index}");
        await ExpectDecoding(() => client.CreateChatGroupAsync("org", "g", []), "group missing id");
        await ExpectDecoding(() => client.CreateChatGroupAsync("org", "g", []), "group null id");
        await ExpectDecoding(() => client.OpenChatDmAsync("org", "member"), "DM missing id");
        await ExpectDecoding(() => client.OpenChatDmAsync("org", "member"), "DM null id");
        await ExpectDecoding(() => client.ListChatChannelsAsync("org"), "channel list missing id");
        await ExpectDecoding(() => client.ListChatMessagesAsync("channel"), "message list missing taskIds");
        await ExpectDecoding(() => client.ListChatMembersAsync("channel"), "member list missing id");
        var valid = await client.PostChatMessageAsync("channel", "x");
        Expect(valid.ThreadRootId is null && valid.AuthorId is null && valid.Author is null && valid.EditedAt is null,
            "valid nullable chat fields did not remain null");
        var validChannel = await client.CreateChatGroupAsync("org", "g", []);
        Expect(validChannel.TeamId is null && validChannel.ProjectId is null, "valid nullable channel fields did not remain null");
        var validMember = (await client.ListChatMembersAsync("channel")).Single();
        Expect(validMember.OrgName is null, "valid member without optional orgName did not remain valid");
        var editedRoot = await client.EditChatMessageAsync("c", "root", UnicodeEditBody);
        Expect(editedRoot.Id == "root" && editedRoot.ThreadRootId is null && editedRoot.CreatedAt == 1 &&
            editedRoot.EditedAt == 2 && editedRoot.ReplyCount == 1 && editedRoot.Body == UnicodeEditBody, "root edit lost its identity or metadata");
        var editedReply = await client.EditChatMessageAsync("c", "reply", "reply edit");
        Expect(editedReply.Id == "reply" && editedReply.ThreadRootId == "root" && editedReply.CreatedAt == 1 &&
            editedReply.EditedAt == 2 && editedReply.Body == "reply edit", "reply edit lost its thread or metadata");
        try { await client.EditChatMessageAsync("c", "reply", "reply edit"); throw new Exception("forbidden edit succeeded"); }
        catch (ApiException error) when (error.Status == 403) { }
        await fixture;
        Expect(served == Responses.Length, "fixture request count did not match malformed and valid responses");
        listener.Stop();
    }

    static async Task ExpectDecoding(Func<Task> call, string what)
    {
        try { await call(); }
        catch (ApiException error) when (error.Kind == ApiErrorKind.Decoding) { return; }
        throw new Exception($"{what} did not return the typed decoding error");
    }

    static async Task ExpectInvalidPath(Func<Task> call, string what)
    {
        try { await call(); }
        catch (ArgumentException) { return; }
        throw new Exception($"{what} was not rejected as an invalid path segment");
    }

    static void Expect(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }
}
