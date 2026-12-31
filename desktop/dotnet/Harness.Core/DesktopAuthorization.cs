using System.Buffers.Text;

using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Harness.Core;

public sealed partial class ApiClient
{
    const string DesktopCallbackPath = "/desktop/callback";
    const string DesktopSessionCookie = "harness_session";
    int desktopAuthorizationActive;

    /// Open the system browser to sign in on this fresh client. Returns false if the user denies.
    public Task<bool> BrowserLoginAsync(Func<Uri, CancellationToken, Task> openBrowser, CancellationToken ct = default) =>
        AuthorizeInBrowserAsync("login", openBrowser, ct);

    /// Open the system browser to confirm with a passkey for this client's existing session.
    public Task<bool> BrowserStepUpAsync(Func<Uri, CancellationToken, Task> openBrowser, CancellationToken ct = default) =>
        AuthorizeInBrowserAsync("step_up", openBrowser, ct);

    async Task<bool> AuthorizeInBrowserAsync(string purpose, Func<Uri, CancellationToken, Task> openBrowser, CancellationToken ct)
    {
        ArgumentNullException.ThrowIfNull(openBrowser);
        ct.ThrowIfCancellationRequested();
        var issuer = new Uri(Origin);
        if (issuer.Scheme != Uri.UriSchemeHttps && issuer.IdnHost != "localhost")
            throw new InvalidOperationException("Browser authorization requires HTTPS or HTTP on localhost.");

        if (Interlocked.Exchange(ref desktopAuthorizationActive, 1) != 0)
            throw new InvalidOperationException("Browser authorization is already in progress.");

        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromMinutes(5));
        try
        {
            var login = purpose == "login";
            var session = cookies.GetCookies(issuer)[DesktopSessionCookie]?.Value;
            if (login && session is not null)
                throw new InvalidOperationException("Browser sign-in requires a fresh API client.");
            if (!login && session is null)
                throw new ApiException(ApiErrorKind.Unauthorized, "Sign in before confirming with a passkey.");

            // Cookie domain matching ignores ports.
            var address = issuer.IdnHost == "127.0.0.1" ? IPAddress.IPv6Loopback : IPAddress.Loopback;
            using var listener = new TcpListener(address, 0) { ExclusiveAddressUse = true };
            listener.Start();
            var host = address.Equals(IPAddress.IPv6Loopback) ? "[::1]" : "127.0.0.1";
            var port = ((IPEndPoint)listener.LocalEndpoint).Port;
            if (port < 1024) throw new InvalidOperationException("The callback listener received an invalid port.");
            var authority = $"{host}:{port.ToString(CultureInfo.InvariantCulture)}";
            var callbackUri = $"http://{authority}{DesktopCallbackPath}";
            var state = Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(32));
            var codeVerifier = Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(32));
            var codeChallenge = Base64Url.EncodeToString(SHA256.HashData(Encoding.ASCII.GetBytes(codeVerifier)));

            // The desktop flow promotes its login cookie only after it verifies the complete reply.
            using var transport = new HttpClient(new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false })
            {
                Timeout = TimeSpan.FromSeconds(15),
            };
            var (createBody, _) = await SendDesktopAsync(transport, "/api/auth/desktop/requests",
                new { purpose, codeChallengeMethod = "S256", codeChallenge, state, callbackUri },
                session, HttpStatusCode.Created, deadline.Token);
            var created = Decode<DesktopAuthorizationCreated>(createBody);
            var expectedUrl = $"{Origin}/#/desktop/authorize/{created.RequestId}";
            if (!IsDesktopRandomValue(created.RequestId) || created.AuthorizationUrl != expectedUrl || created.ExpiresAt <= 0)
                throw new ApiException(ApiErrorKind.Decoding, "The backend returned an invalid browser authorization request.");

            var remaining = created.ExpiresAt - DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            if (remaining <= 0) throw new TimeoutException("Browser authorization expired.");
            // The server can shorten the deadline. The local five-minute limit still applies.
            using var serverDeadline = CancellationTokenSource.CreateLinkedTokenSource(deadline.Token);
            serverDeadline.CancelAfter(TimeSpan.FromMilliseconds(Math.Min(remaining, 300_000)));
            var authorizeToken = serverDeadline.Token;
            try
            {
                authorizeToken.ThrowIfCancellationRequested();
                await openBrowser(new Uri(expectedUrl), authorizeToken).WaitAsync(authorizeToken);
                var code = await ReceiveDesktopCallbackAsync(listener, authority, state, authorizeToken);
                listener.Stop();
                authorizeToken.ThrowIfCancellationRequested();
                if (code is null) return false;

                if (!string.Equals(session, cookies.GetCookies(issuer)[DesktopSessionCookie]?.Value, StringComparison.Ordinal))
                    throw new InvalidOperationException("The native session changed during browser authorization.");

                var (redeemBody, setCookies) = await SendDesktopAsync(transport, "/api/auth/desktop/redeem",
                    new { code, codeVerifier, state, callbackUri }, session, HttpStatusCode.OK, authorizeToken);
                if (!DesktopRedeemed(redeemBody))
                    throw new ApiException(ApiErrorKind.Decoding, "The backend returned an invalid browser authorization result.");

                var loginCookie = login ? ReadDesktopLoginCookie(issuer, setCookies) : null;
                if (!string.Equals(session, cookies.GetCookies(issuer)[DesktopSessionCookie]?.Value, StringComparison.Ordinal))
                    throw new InvalidOperationException("The native session changed during browser authorization.");

                authorizeToken.ThrowIfCancellationRequested();
                if (loginCookie is not null) cookies.Add(issuer, loginCookie);
                return true;
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested && serverDeadline.IsCancellationRequested)
            {
                throw new TimeoutException("Browser authorization expired.");
            }
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested && deadline.IsCancellationRequested)
        {
            throw new TimeoutException("Browser authorization expired.");
        }
        finally
        {
            Volatile.Write(ref desktopAuthorizationActive, 0);
        }
    }

    async Task<(byte[] Body, string[] SetCookies)> SendDesktopAsync(HttpClient transport, string path,
        object body, string? session, HttpStatusCode expectedStatus, CancellationToken ct)
    {
        using var request = BuildRequest(HttpMethod.Post, path, body);
        if (session is not null)
        {
            if (!IsDesktopRandomValue(session))
                throw new ApiException(ApiErrorKind.Unauthorized, "The native session is invalid.");
            request.Headers.Add("Cookie", $"{DesktopSessionCookie}={session}");
        }

        try
        {
            using var response = await transport.SendAsync(request, ct);
            if (response.StatusCode != expectedStatus)
            {
                var kind = response.StatusCode switch
                {
                    HttpStatusCode.Unauthorized => ApiErrorKind.Unauthorized,
                    HttpStatusCode.Forbidden => ApiErrorKind.Forbidden,
                    HttpStatusCode.NotImplemented => ApiErrorKind.NotImplemented,
                    _ => ApiErrorKind.Server,
                };
                var code = (int)response.StatusCode;
                throw new ApiException(kind, $"Browser authorization failed (HTTP {code}).", code);
            }
            var bodyBytes = await response.Content.ReadAsByteArrayAsync(ct);
            return (bodyBytes, response.Headers.TryGetValues("Set-Cookie", out var headers) ? headers.ToArray() : []);
        }
        catch (HttpRequestException)
        {
            throw ApiException.Transport("browser authorization request failed");
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            throw ApiException.Transport("browser authorization request timed out");
        }
    }

    static bool DesktopRedeemed(byte[] body)
    {
        try
        {
            using var document = JsonDocument.Parse(body);
            var root = document.RootElement;
            return root.ValueKind == JsonValueKind.Object && root.EnumerateObject().Count() == 1 &&
                root.TryGetProperty("ok", out var ok) && ok.ValueKind == JsonValueKind.True;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    static Cookie ReadDesktopLoginCookie(Uri issuer, string[] setCookies)
    {
        if (setCookies is [var header])
        {
            try
            {
                var staged = new CookieContainer();
                staged.SetCookies(issuer, header);
                var parsed = staged.GetCookies(issuer);
                if (parsed.Count == 1 && parsed[DesktopSessionCookie] is { Path: "/", HttpOnly: true } session &&
                    session.Secure == (issuer.Scheme == Uri.UriSchemeHttps) && IsDesktopRandomValue(session.Value))
                {
                    return new Cookie(DesktopSessionCookie, session.Value, "/")
                    {
                        HttpOnly = true,
                        Secure = session.Secure,
                        Expires = session.Expires,
                    };
                }
            }
            catch (CookieException)
            {
                throw new ApiException(ApiErrorKind.Decoding, "The backend returned an invalid native session cookie.");
            }
        }
        throw new ApiException(ApiErrorKind.Decoding, "The backend returned an invalid native session cookie.");
    }

    static async Task<string?> ReceiveDesktopCallbackAsync(TcpListener listener, string authority, string state, CancellationToken ct)
    {
        while (true)
        {
            using var connection = await listener.AcceptTcpClientAsync(ct);
            using var readDeadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
            readDeadline.CancelAfter(TimeSpan.FromSeconds(2));
            var stream = connection.GetStream();
            string? code;
            bool accepted;
            try
            {
                (accepted, code) = ParseDesktopCallback(await ReadDesktopCallbackAsync(stream, readDeadline.Token), authority, state);
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested && readDeadline.IsCancellationRequested)
            {
                continue;
            }
            catch (IOException) when (!ct.IsCancellationRequested)
            {
                continue;
            }

            try
            {
                await stream.WriteAsync(accepted ?
                    "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\n\r\nReturn to Harness to continue."u8.ToArray() :
                    "HTTP/1.1 400 Bad Request\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"u8.ToArray(),
                    readDeadline.Token);
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested && readDeadline.IsCancellationRequested)
            {
                // A valid redirect is consumed even if the browser did not read our reply.
            }
            catch (IOException) when (!ct.IsCancellationRequested)
            {
                // A disconnected browser cannot undo a valid redirect.
            }
            ct.ThrowIfCancellationRequested();
            if (accepted) return code;
        }
    }

    static async Task<string> ReadDesktopCallbackAsync(NetworkStream stream, CancellationToken ct)
    {
        var request = new byte[8192];
        var length = 0;
        while (length < request.Length)
        {
            var read = await stream.ReadAsync(request.AsMemory(length), ct);
            if (read == 0) break;
            var searchFrom = Math.Max(0, length - 3);
            length += read;
            var end = request.AsSpan(searchFrom, length - searchFrom).IndexOf("\r\n\r\n"u8);
            if (end < 0) continue;
            if (searchFrom + end + 4 != length) break;
            return Encoding.ASCII.GetString(request, 0, searchFrom + end);
        }
        return "";
    }

    static (bool Accepted, string? Code) ParseDesktopCallback(string request, string authority, string state)
    {
        var lines = request.Split("\r\n", StringSplitOptions.None);
        var requestLine = lines[0].Split(' ');
        if (requestLine is not ["GET", var target, "HTTP/1.1"] ||
            !target.StartsWith(DesktopCallbackPath + "?", StringComparison.Ordinal))
            return (false, null);

        var matchesHost = false;
        foreach (var header in lines.Skip(1))
        {
            var colon = header.IndexOf(':');
            if (colon <= 0 || !header[..colon].All(IsHeaderName) ||
                header[(colon + 1)..].Any(c => c != '\t' && (c < ' ' || c == '\u007f')))
                return (false, null);
            var name = header[..colon];
            if (name.Equals("Content-Length", StringComparison.OrdinalIgnoreCase) ||
                name.Equals("Transfer-Encoding", StringComparison.OrdinalIgnoreCase))
                return (false, null);
            if (!name.Equals("Host", StringComparison.OrdinalIgnoreCase)) continue;
            if (matchesHost || header[(colon + 1)..].Trim(' ', '\t') != authority)
                return (false, null);
            matchesHost = true;
        }

        // Every allowed value is already URL-safe, so encoded or additional parameters are invalid.
        var query = target[(DesktopCallbackPath.Length + 1)..].Split('&');
        if (!matchesHost || query.Length != 2) return (false, null);
        if (query[1] == "state=" + state) return ParseDesktopDecision(query[0]);
        if (query[0] == "state=" + state) return ParseDesktopDecision(query[1]);
        return (false, null);
    }

    static (bool Accepted, string? Code) ParseDesktopDecision(string parameter)
    {
        if (parameter == "error=access_denied") return (true, null);
        return parameter.StartsWith("code=", StringComparison.Ordinal) && IsDesktopRandomValue(parameter[5..])
            ? (true, parameter[5..]) : (false, null);
    }

    static bool IsHeaderName(char c) => char.IsAsciiLetterOrDigit(c) || "!#$%&'*+-.^`_|~".Contains(c);

    static bool IsDesktopRandomValue(string? value) =>
        value is { Length: 43 } && "AEIMQUYcgkosw048".Contains(value[^1]) &&
        value.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_');

    sealed record DesktopAuthorizationCreated(string RequestId, string AuthorizationUrl, long ExpiresAt);
}
