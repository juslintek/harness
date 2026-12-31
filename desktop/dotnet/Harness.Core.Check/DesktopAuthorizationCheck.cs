using System.Buffers.Text;
using System.Net;
using System.Diagnostics.Tracing;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Harness.Core;

static class DesktopAuthorizationCheck
{
    static readonly string RequestId = new('A', 43);
    static readonly string NativeCookie = "harness_session=" + new string('C', 42) + "A";
    static readonly string Code = new string('B', 42) + "A";

    public static async Task Run()
    {
        using var probe = new TcpListener(IPAddress.Loopback, 0);
        probe.Start();
        var port = ((IPEndPoint)probe.LocalEndpoint).Port;
        probe.Stop();

        var origin = $"http://localhost:{port}";
        using var backend = new HttpListener();
        backend.Prefixes.Add(origin + "/");
        backend.Start();
        using var client = new ApiClient(origin);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));

        await Exchange(client.BrowserLoginAsync, "login", null, "approve");
        await Exchange(client.BrowserStepUpAsync, "step_up", NativeCookie, "approve");
        await CheckMe(client, NativeCookie);
        using var fresh = new ApiClient(origin);
        await Exchange(fresh.BrowserLoginAsync, "login", null, "deny");
        await Exchange(fresh.BrowserLoginAsync, "login", null, "cancel");
        await Exchange(fresh.BrowserLoginAsync, "login", null, "mismatched-url");
        await Exchange(fresh.BrowserLoginAsync, "login", null, "expired");
        await Exchange(fresh.BrowserLoginAsync, "login", null, "cancel-redeem");
        await CheckMe(fresh, null);

        async Task CheckMe(ApiClient checkedClient, string? expectedCookie)
        {
            var me = checkedClient.MeAsync(timeout.Token);
            var request = await backend.GetContextAsync().WaitAsync(timeout.Token);
            Expect(request.Request.RawUrl == "/api/auth/me" && request.Request.Headers["Cookie"] == expectedCookie,
                "desktop authorization altered the active cookie on an incomplete or unrelated response");
            await Reply(request.Response, 401, new { error = "unauthorized" }, timeout.Token);
            try { await me; }
            catch (ApiException error) when (error.Kind == ApiErrorKind.Unauthorized) { return; }
            throw new Exception("fixture did not reject the auth/me probe");
        }

        async Task Exchange(Func<Func<Uri, CancellationToken, Task>, CancellationToken, Task<bool>> authorize,
            string purpose, string? cookie, string decision)
        {
            using var run = CancellationTokenSource.CreateLinkedTokenSource(timeout.Token);
            var browser = new TaskCompletionSource<Uri>(TaskCreationOptions.RunContinuationsAsynchronously);
            var authorization = authorize((url, _) =>
            {
                browser.SetResult(url);
                return Task.CompletedTask;
            }, run.Token);

            var request = await backend.GetContextAsync().WaitAsync(timeout.Token);
            CheckRequest(request.Request, "/api/auth/desktop/requests", origin, cookie);
            using var body = await JsonDocument.ParseAsync(request.Request.InputStream, cancellationToken: timeout.Token);
            var create = body.RootElement;
            var state = create.GetProperty("state").GetString()!;
            var challenge = create.GetProperty("codeChallenge").GetString()!;
            var callbackUri = create.GetProperty("callbackUri").GetString()!;
            var callback = new Uri(callbackUri);
            Expect(create.EnumerateObject().Count() == 5 && create.GetProperty("purpose").GetString() == purpose &&
                create.GetProperty("codeChallengeMethod").GetString() == "S256", "create body differed from the desktop contract");
            Expect(Base64Url.DecodeFromChars(state).Length == 32 && Base64Url.DecodeFromChars(challenge).Length == 32 && state != challenge,
                "create did not contain independent state and challenge");
            Expect(callback.Port >= 1024 && callbackUri == $"http://127.0.0.1:{callback.Port}/desktop/callback",
                "callback URI was not canonical numeric loopback");
            using (var prebound = new TcpClient())
                await prebound.ConnectAsync(IPAddress.Loopback, callback.Port, timeout.Token);

            var trustedUrl = origin + "/#/desktop/authorize/" + RequestId;
            var expiresAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + (decision == "expired" ? -1000 : 20_000);
            request.Response.Headers.Add("Set-Cookie", $"harness_session={Code}; Path=/; HttpOnly");
            await Reply(request.Response, 201, new
            {
                requestId = RequestId,
                authorizationUrl = decision == "mismatched-url" ? "https://example.test/#/desktop/authorize/" + RequestId : trustedUrl,
                expiresAt,
            }, timeout.Token);

            if (decision is "mismatched-url" or "expired")
            {
                try { await authorization.WaitAsync(timeout.Token); }
                catch (ApiException error) when (decision == "mismatched-url" && error.Kind == ApiErrorKind.Decoding)
                {
                    Expect(!browser.Task.IsCompleted, "untrusted authorization URL reached the browser");
                    return;
                }
                catch (TimeoutException) when (decision == "expired")
                {
                    Expect(!browser.Task.IsCompleted, "expired request reached the browser");
                    return;
                }
                throw new Exception("invalid authorization response was accepted");
            }

            Expect((await browser.Task.WaitAsync(timeout.Token)).OriginalString == trustedUrl, "browser received a different authorization URL");
            if (decision == "cancel")
            {
                using var stalled = new TcpClient();
                await stalled.ConnectAsync(IPAddress.Loopback, callback.Port, timeout.Token);
                await stalled.GetStream().WriteAsync("GET /desktop/callback"u8.ToArray(), timeout.Token);
                run.Cancel();
                try { await authorization.WaitAsync(timeout.Token); }
                catch (OperationCanceledException) when (run.IsCancellationRequested)
                {
                    await CheckListenerClosed(callback.Port, timeout.Token);
                    return;
                }
                throw new Exception("cancelled callback was accepted");
            }

            var target = $"/desktop/callback?code={Code}&state={state}";
            Expect(await Callback(callback, $"/desktop/callback?code={Code}&state={RequestId}", callback.Authority, timeout.Token) == 400,
                "callback accepted mismatched state");
            Expect(await Callback(callback, target + "&state=" + state, callback.Authority, timeout.Token) == 400,
                "callback accepted duplicate state");
            Expect(await Callback(callback, "/x/.." + target, callback.Authority, timeout.Token) == 400,
                "callback accepted a normalized path");
            Expect(await Callback(callback, target, $"localhost:{callback.Port}", timeout.Token) == 400,
                "callback accepted an alternate Host");
            if (decision == "deny")
            {
                Expect(await Callback(callback, $"/desktop/callback?error=access_denied&state={state}", callback.Authority, timeout.Token) == 200,
                    "callback rejected an explicit denial");
                Expect(!await authorization.WaitAsync(timeout.Token), "denial was treated as approval");
            }
            else
            {
                using var buffer = decision == "cancel-redeem" ? new ResponseBufferListener() : null;
                Expect(await Callback(callback, target, callback.Authority, timeout.Token) == 200, "callback rejected a valid approval");
                var redeem = await backend.GetContextAsync().WaitAsync(timeout.Token);
                CheckRequest(redeem.Request, "/api/auth/desktop/redeem", origin, cookie);
                using var redemption = await JsonDocument.ParseAsync(redeem.Request.InputStream, cancellationToken: timeout.Token);
                var grant = redemption.RootElement;
                var verifier = grant.GetProperty("codeVerifier").GetString()!;
                Expect(grant.EnumerateObject().Count() == 4 && grant.GetProperty("state").GetString() == state &&
                    grant.GetProperty("callbackUri").GetString() == callbackUri && grant.GetProperty("code").GetString() == Code,
                    "redemption was not bound to the callback and request");
                Expect(Base64Url.DecodeFromChars(verifier).Length == 32 && verifier != state &&
                    Base64Url.EncodeToString(SHA256.HashData(Encoding.ASCII.GetBytes(verifier))) == challenge,
                    "redemption verifier did not produce the create challenge");
                await CheckListenerClosed(callback.Port, timeout.Token);
                redeem.Response.Headers.Add("Set-Cookie", (purpose == "login" ? NativeCookie : $"harness_session={Code}") + "; Path=/; HttpOnly");
                if (decision == "cancel-redeem")
                {
                    redeem.Response.StatusCode = 200;
                    redeem.Response.ContentType = "application/json";
                    redeem.Response.ContentLength64 = 11;
                    await redeem.Response.OutputStream.WriteAsync("{\"ok\":"u8.ToArray(), timeout.Token);
                    await redeem.Response.OutputStream.FlushAsync(timeout.Token);
                    await buffer!.Started.Task.WaitAsync(timeout.Token);
                    run.Cancel();
                    try { await authorization.WaitAsync(timeout.Token); }
                    catch (OperationCanceledException) when (run.IsCancellationRequested)
                    {
                        redeem.Response.Abort();
                        return;
                    }
                    throw new Exception("cancelled redemption body was accepted");
                }
                await Reply(redeem.Response, 200, new { ok = true }, timeout.Token);
                Expect(await authorization.WaitAsync(timeout.Token), "successful redemption did not finish authorization");
            }
            await CheckListenerClosed(callback.Port, timeout.Token);
        }
    }

    sealed class ResponseBufferListener : EventListener
    {
        public TaskCompletionSource Started { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        protected override void OnEventSourceCreated(EventSource source)
        {
            if (source.Name == "System.Net.Http") EnableEvents(source, EventLevel.Informational);
        }

        protected override void OnEventWritten(EventWrittenEventArgs eventData)
        {
            if (eventData.EventName == "ResponseContentStart") Started.TrySetResult();
        }
    }

    static void CheckRequest(HttpListenerRequest request, string path, string origin, string? cookie) =>
        Expect(request.HttpMethod == "POST" && request.RawUrl == path && request.Headers["Origin"] == origin &&
            request.Headers["Authorization"] is null && request.Headers["Cookie"] == cookie, "desktop API request used the wrong origin, method, or credentials");

    static async Task Reply(HttpListenerResponse response, int status, object payload, CancellationToken ct)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(payload);
        response.StatusCode = status;
        response.ContentType = "application/json";
        response.ContentLength64 = bytes.Length;
        await response.OutputStream.WriteAsync(bytes, ct);
        response.Close();
    }

    static async Task<int> Callback(Uri callback, string target, string host, CancellationToken ct)
    {
        using var connection = new TcpClient();
        await connection.ConnectAsync(IPAddress.Loopback, callback.Port, ct);
        var stream = connection.GetStream();
        await stream.WriteAsync(Encoding.ASCII.GetBytes($"GET {target} HTTP/1.1\r\nHost: {host}\r\n\r\n"), ct);
        using var reader = new StreamReader(stream);
        var response = await reader.ReadLineAsync(ct);
        return int.Parse(response!.Split(' ')[1]);
    }

    static async Task CheckListenerClosed(int port, CancellationToken ct)
    {
        using var connection = new TcpClient();
        try { await connection.ConnectAsync(IPAddress.Loopback, port, ct); }
        catch (SocketException error) when (error.SocketErrorCode == SocketError.ConnectionRefused) { return; }
        throw new Exception("callback listener accepted a second connection after the flow ended");
    }

    static void Expect(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }
}
