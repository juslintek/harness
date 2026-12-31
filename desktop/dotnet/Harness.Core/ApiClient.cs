using System.Net;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;

namespace Harness.Core;

public enum ApiErrorKind { Unauthorized, Forbidden, NotImplemented, Server, Transport, Decoding }

public sealed class ApiException : Exception
{
    public ApiErrorKind Kind { get; }
    public int? Status { get; }
    public string? Code { get; }
    public string? Error { get; }
    public string? Reason { get; }
    public double[] Open { get; }
    public string? HolderId { get; }

    public ApiException(ApiErrorKind kind, string message, int? status = null, string? code = null,
        Exception? inner = null, string? error = null, string? reason = null, double[]? open = null, string? holderId = null)
        : base(message, inner)
    {
        Kind = kind;
        Status = status;
        Code = code;
        Error = error;
        Reason = reason;
        Open = open ?? [];
        HolderId = holderId;
    }

    internal static ApiException Transport(string message, Exception? inner = null) =>
        new(ApiErrorKind.Transport, $"Could not reach the backend: {message}", inner: inner);
}

public sealed record User(string Id, string Email, string Name, bool InstanceAdmin, long CreatedAt);

public sealed record SessionSummary(string Id, string Method, long? StepUpAt, bool StepUpFresh);

public sealed record Me(User User, SessionSummary Session);

public sealed record SessionInfo(string Id, string Method, string? UserAgent, long CreatedAt, long LastSeenAt, long ExpiresAt, bool Current)
{
    public DateTimeOffset Created => DateTimeOffset.FromUnixTimeMilliseconds(CreatedAt);
    public DateTimeOffset LastSeen => DateTimeOffset.FromUnixTimeMilliseconds(LastSeenAt);
}

public sealed record Health(bool Ok, string InstanceId, string Version);

/// The session cookie lives only in this client's in-memory CookieContainer, so it dies with the process.
public sealed partial class ApiClient : IDisposable
{
    static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    readonly HttpClient http;
    readonly CookieContainer cookies = new();
    readonly SocketsHttpHandler handler;
    readonly HttpMessageInvoker realtimeTransport;
    public string Origin { get; }

    public ApiClient(int port) : this(new Uri($"http://localhost:{port}", UriKind.Absolute)) { }

    public ApiClient(string origin)
        : this(Uri.TryCreate(origin, UriKind.Absolute, out var parsed)
            ? parsed
            : throw new ArgumentException("A valid absolute HTTP or HTTPS origin is required.", nameof(origin))) { }

    public ApiClient(Uri origin)
    {
        ArgumentNullException.ThrowIfNull(origin);
        Origin = NormalizeOrigin(origin);
        handler = new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            CookieContainer = cookies,
            UseCookies = true,
        };
        http = new HttpClient(handler, disposeHandler: false)
        {
            Timeout = TimeSpan.FromSeconds(15),
        };
        realtimeTransport = new HttpMessageInvoker(handler, disposeHandler: false);
    }

    static string NormalizeOrigin(Uri origin)
    {
        var raw = origin.OriginalString;
        if (!origin.IsAbsoluteUri || !string.Equals(raw, raw.Trim(), StringComparison.Ordinal) ||
            raw.Any(char.IsControl) || origin.UserInfo.Length != 0 || origin.Query.Length != 0 || origin.Fragment.Length != 0 ||
            origin.AbsolutePath != "/" || origin.Port == 0)
            throw new ArgumentException("The URI must contain only an origin, without credentials, path, query, or fragment.", nameof(origin));

        var authorityStart = raw.IndexOf("://", StringComparison.Ordinal);
        if (authorityStart < 0)
            throw new ArgumentException("A valid absolute HTTP or HTTPS origin is required.", nameof(origin));
        var authorityEnd = raw.IndexOfAny(['/', '?', '#'], authorityStart + 3);
        if (authorityEnd >= 0 && raw[authorityEnd..] != "/")
            throw new ArgumentException("The URI must not contain a path, query, or fragment.", nameof(origin));
        var authority = raw[(authorityStart + 3)..(authorityEnd < 0 ? raw.Length : authorityEnd)];
        string rawHost;
        if (authority.StartsWith("[", StringComparison.Ordinal))
        {
            var bracketEnd = authority.IndexOf(']');
            if (bracketEnd < 0) throw new ArgumentException("The URI contains an invalid host.", nameof(origin));
            rawHost = authority[1..bracketEnd];
        }
        else rawHost = authority.Split(':', 2)[0];

        var https = origin.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
        var http = origin.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase);
        if (!https && !http)
            throw new ArgumentException("Only HTTP and HTTPS origins are supported.", nameof(origin));

        if (Uri.CheckHostName(origin.DnsSafeHost) == UriHostNameType.Unknown)
            throw new ArgumentException("The URI must contain a supported IP address or DNS host.", nameof(origin));

        if (http)
        {
            var localhost = rawHost.Equals("localhost", StringComparison.OrdinalIgnoreCase);
            var loopbackIp = IPAddress.TryParse(rawHost, out var address) && IPAddress.IsLoopback(address) &&
                (address.AddressFamily != System.Net.Sockets.AddressFamily.InterNetwork || rawHost == address.ToString());
            if (!localhost && !loopbackIp)
                throw new ArgumentException("HTTP is allowed only for localhost or a loopback IP address.", nameof(origin));
        }

        var host = origin.HostNameType == UriHostNameType.IPv6 ? $"[{origin.IdnHost}]" : origin.IdnHost;
        var port = origin.IsDefaultPort ? "" : $":{origin.Port}";
        return $"{origin.Scheme.ToLowerInvariant()}://{host}{port}";
    }

    public void Dispose()
    {
        http.Dispose();
        realtimeTransport.Dispose();
        handler.Dispose();
    }

    public async Task<Health> HealthAsync(CancellationToken ct = default) =>
        Decode<Health>(await SendAsync(HttpMethod.Get, "/api/health", null, ct));

    public async Task<OnboardingStatus> OnboardingStatusAsync(CancellationToken ct = default) =>
        Decode<OnboardingStatus>(await SendAsync(HttpMethod.Get, "/api/onboarding/status", null, ct));

    public async Task<CloudflareStatus> CloudflareStatusAsync(CancellationToken ct = default) =>
        Decode<CloudflareStatus>(await SendAsync(HttpMethod.Get, "/api/auth/cloudflare/status", null, ct));

    public async Task<IReadOnlyList<OidcPublicProvider>> OidcPublicProvidersAsync(CancellationToken ct = default) =>
        Decode<List<OidcPublicProvider>>(await SendAsync(HttpMethod.Get, "/api/auth/oidc/providers/public", null, ct));

    public async Task RequestCodeAsync(string email, CancellationToken ct = default) =>
        await SendAsync(HttpMethod.Post, "/api/auth/email/request", new { email }, ct);

    public async Task<User> VerifyAsync(string email, string code, CancellationToken ct = default) =>
        Decode<VerifyReply>(await SendAsync(HttpMethod.Post, "/api/auth/email/verify", new { email, code }, ct)).User;

    public async Task<Me> MeAsync(CancellationToken ct = default) =>
        Decode<Me>(await SendAsync(HttpMethod.Get, "/api/auth/me", null, ct));

    public async Task<IReadOnlyList<SessionInfo>> SessionsAsync(CancellationToken ct = default) =>
        Decode<List<SessionInfo>>(await SendAsync(HttpMethod.Get, "/api/auth/sessions", null, ct));

    public async Task RevokeSessionAsync(string id, CancellationToken ct = default) =>
        await SendAsync(HttpMethod.Delete, $"/api/auth/sessions/{Uri.EscapeDataString(id)}", null, ct);

    public async Task LogoutAsync(CancellationToken ct = default) =>
        await SendAsync(HttpMethod.Post, "/api/auth/logout", null, ct);

    /// Raw GET for routes that have no typed method yet.
    public Task<byte[]> GetAsync(string path, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Get, path, null, ct);

    sealed record VerifyReply(User User);
    sealed record ErrorBody(string Error);

    HttpRequestMessage BuildRequest(HttpMethod method, string path, object? body)
    {
        ArgumentNullException.ThrowIfNull(path);
        if (path.Length == 0 || path[0] != '/' || path.StartsWith("//", StringComparison.Ordinal) || path.StartsWith("/\\", StringComparison.Ordinal))
            throw new ArgumentException("The API path must be rooted at this origin.", nameof(path));

        var origin = new Uri(Origin);
        if (!Uri.TryCreate(origin, path, out var url) ||
            !url.Scheme.Equals(origin.Scheme, StringComparison.OrdinalIgnoreCase) ||
            !url.IdnHost.Equals(origin.IdnHost, StringComparison.OrdinalIgnoreCase) || url.Port != origin.Port)
            throw new ArgumentException("The API path must resolve to this origin.", nameof(path));
        var request = new HttpRequestMessage(method, url);
        request.Headers.TryAddWithoutValidation("Origin", Origin);
        if (body is not null)
            request.Content = new StringContent(JsonSerializer.Serialize(body, Json), Encoding.UTF8, "application/json");

        return request;
    }

    async Task<byte[]> SendAsync(HttpMethod method, string path, object? body, CancellationToken ct)
    {
        using var request = BuildRequest(method, path, body);
        HttpStatusCode status;
        byte[] data;
        try
        {
            using var response = await http.SendAsync(request, ct);
            status = response.StatusCode;
            data = await response.Content.ReadAsByteArrayAsync(ct);
        }
        catch (HttpRequestException e)
        {
            throw ApiException.Transport(e.Message, e);
        }
        catch (OperationCanceledException e) when (!ct.IsCancellationRequested)
        {
            throw ApiException.Transport("request timed out", e); // HttpClient.Timeout, not the caller
        }

        var code = (int)status;
        if (code is >= 200 and < 300) return data;
        var (error, reason, open, holderId) = ReadActionError(data);
        switch (code)
        {
            case 401: throw new ApiException(ApiErrorKind.Unauthorized, "Not signed in, or the credentials were rejected.", code,
                error: error, reason: reason, open: open, holderId: holderId);
            case 403: throw new ApiException(ApiErrorKind.Forbidden, error ?? "This account is not allowed to do that.", code,
                error: error, reason: reason, open: open, holderId: holderId);
            case 501: throw new ApiException(ApiErrorKind.NotImplemented, "The backend does not implement this yet.", code,
                error: error, reason: reason, open: open, holderId: holderId);
        }
        var errorCode = error ?? "unknown";
        throw new ApiException(ApiErrorKind.Server, $"Server error {code}: {errorCode}", code, errorCode,
            error: error, reason: reason, open: open, holderId: holderId);
    }

    static (string? Error, string? Reason, double[]? Open, string? HolderId) ReadActionError(byte[] data)
    {
        try
        {
            using var document = JsonDocument.Parse(data);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return (null, null, null, null);
            var error = root.TryGetProperty("error", out var errorValue) && errorValue.ValueKind == JsonValueKind.String
                ? errorValue.GetString() : null;
            var reason = root.TryGetProperty("reason", out var reasonValue) && reasonValue.ValueKind == JsonValueKind.String
                ? reasonValue.GetString() : null;
            var holderId = root.TryGetProperty("holderId", out var holderValue) && holderValue.ValueKind == JsonValueKind.String
                ? holderValue.GetString() : null;
            double[]? open = null;
            if (root.TryGetProperty("open", out var openValue) && openValue.ValueKind == JsonValueKind.Array &&
                openValue.EnumerateArray().All(number => number.ValueKind == JsonValueKind.Number &&
                    number.TryGetDouble(out var parsed) && double.IsFinite(parsed)))
                open = openValue.EnumerateArray().Select(number => number.GetDouble()).ToArray();
            return (error, reason, open, holderId);
        }
        catch (JsonException) { return (null, null, null, null); }
    }

    static T Decode<T>(byte[] data)
    {
        try
        {
            return JsonSerializer.Deserialize<T>(data, Json) ?? throw new JsonException("empty body");
        }
        catch (JsonException e)
        {
            throw new ApiException(ApiErrorKind.Decoding, $"Unexpected response from the backend: {e.Message}", inner: e);
        }
    }
}
