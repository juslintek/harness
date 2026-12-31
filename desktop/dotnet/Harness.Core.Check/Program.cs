using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using Harness.Core;

if (args is ["--stall-child", var readyFile])
{
    Console.WriteLine("stdout remains open");
    Console.Error.WriteLine("stderr remains open");
    await Console.Out.FlushAsync();
    await Console.Error.FlushAsync();
    var pendingReadyFile = $"{readyFile}.tmp";
    await File.WriteAllTextAsync(pendingReadyFile, Environment.ProcessId.ToString());
    File.Move(pendingReadyFile, readyFile);
    await Task.Delay(Timeout.InfiniteTimeSpan);
    return 0;
}

string binary;
try { binary = FindBinary(); }
catch (FileNotFoundException e)
{
    Console.Error.WriteLine($"FAIL setup: {e.Message}");
    return 1;
}

var started = new List<BackendProcess>();
var homes = new List<string>();

var scenarios = new (string Name, Func<Task> Run)[]
{
    ("stalled-child-times-out-and-is-killed", StalledChildTimesOutAndIsKilled),
    ("origin-validation", OriginValidation),
    ("chat-path-and-response-contract", ChatApiCheck.Run),
    ("desktop-browser-authorization", DesktopAuthorizationCheck.Run),
    ("onboarding-guides-and-service-args", OnboardingGuidesCheck),
    ("remote-origin-live-backend", RemoteOriginLiveBackend),
    ("redirect-does-not-forward-verification", RedirectDoesNotForwardVerification),
    ("start-health-stop-leaves-no-child", StartHealthStop),
    ("email-sign-in-flow", EmailSignInFlow),
    ("wrong-code-and-forbidden-route", WrongCodeAndForbidden),
    ("killed-child-is-reported", KilledChild),
};

var failed = false;
foreach (var (name, run) in scenarios)
{
    try
    {
        await run();
        Console.WriteLine($"PASS {name}");
    }
    catch (Exception e)
    {
        failed = true;
        Console.WriteLine($"FAIL {name}: {e.Message}");
    }
    finally
    {
        foreach (var backend in started) backend.Stop();
        foreach (var home in homes)
        {
            try { Directory.Delete(home, recursive: true); }
            catch (IOException) { } // temp dir, a leftover is harmless
        }
        started.Clear();
        homes.Clear();
    }
}
return failed ? 1 : 0;

Task OnboardingGuidesCheck()
{
    var keys = OnboardingGuides.All.Select(g => g.Key).ToArray();
    Expect(keys.SequenceEqual(["windows", "linux", "macos", "android", "ios"]), "expected all 5 platform guides");
    var args = OnboardingGuides.ServiceInstallArguments(4100, "/tmp/harness-home");
    Expect(args.SequenceEqual(["service", "install", "--port", "4100", "--host", "127.0.0.1", "--home", "/tmp/harness-home"]), "unexpected service install args");
    var opts = new System.Text.Json.JsonSerializerOptions(System.Text.Json.JsonSerializerDefaults.Web);
    var cf = System.Text.Json.JsonSerializer.Deserialize<CloudflareStatus>(
        """{"enabled":true,"name":"Cloudflare Access","teamDomain":"acme.cloudflareaccess.com"}""", opts);
    Expect(cf is { Enabled: true, TeamDomain: "acme.cloudflareaccess.com" }, "cloudflare status decode mismatch");
    var oidc = System.Text.Json.JsonSerializer.Deserialize<List<OidcPublicProvider>>(
        """[{"id":"p1","name":"Cloudflare OIDC"}]""", opts);
    Expect(oidc is { Count: 1 } && oidc[0].Id == "p1", "oidc provider decode mismatch");
    return Task.CompletedTask;
}

async Task StalledChildTimesOutAndIsKilled()
{
    var readyFile = Path.Combine(Path.GetTempPath(), $"harness-core-stall-{Guid.NewGuid():N}");
    var start = new ProcessStartInfo(Environment.GetEnvironmentVariable("DOTNET_HOST_PATH") ?? "dotnet")
    {
        UseShellExecute = false,
        RedirectStandardOutput = true,
        RedirectStandardError = true,
    };
    start.ArgumentList.Add(System.Reflection.Assembly.GetExecutingAssembly().Location);
    start.ArgumentList.Add("--stall-child");
    start.ArgumentList.Add(readyFile);

    try
    {
        var execution = RunOwnedProcess(start, TimeSpan.FromSeconds(3), "stalled check child");
        using var readinessTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        while (!File.Exists(readyFile))
        {
            if (execution.IsCompleted) await execution;
            await Task.Delay(20, readinessTimeout.Token);
        }
        Expect(int.TryParse(await File.ReadAllTextAsync(readyFile), out var childPid), "stalled child did not publish its process ID");

        if (await Task.WhenAny(execution, Task.Delay(TimeSpan.FromSeconds(10))) != execution)
        {
            using var child = Process.GetProcessById(childPid);
            if (!child.HasExited) child.Kill(entireProcessTree: true);
            using var cleanupTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            await child.WaitForExitAsync(cleanupTimeout.Token);
            try { await execution; }
            catch (Exception error) { throw new Exception("the process helper did not enforce its own deadline", error); }
            throw new Exception("the process helper returned only after the fixture test killed its child");
        }

        var timedOut = false;
        try { await execution; }
        catch (TimeoutException) { timedOut = true; }
        Expect(timedOut, "stalled child did not hit the process deadline");
        Expect(!IsAlive(childPid), "stalled child remained alive after timeout cleanup");
    }
    finally
    {
        if (File.Exists(readyFile)) File.Delete(readyFile);
        if (File.Exists($"{readyFile}.tmp")) File.Delete($"{readyFile}.tmp");
    }
}

static string FindBinary()
{
    var fromEnv = Environment.GetEnvironmentVariable("HARNESS_BIN");
    var tried = new List<string>();
    if (!string.IsNullOrEmpty(fromEnv)) tried.Add(fromEnv);
    else
        for (var dir = new DirectoryInfo(Directory.GetCurrentDirectory()); dir is not null; dir = dir.Parent)
            tried.Add(Path.Combine(dir.FullName, "zig", "zig-out", "bin", "harness"));
    foreach (var path in tried)
        if (File.Exists(path)) return path;
    throw new FileNotFoundException(
        $"harness binary not found (tried {(fromEnv is null or "" ? "zig/zig-out/bin/harness in every parent directory" : fromEnv)}). " +
        "Build it with: cd zig && zig build -Doptimize=ReleaseSafe -Dembed-ui=false (or set HARNESS_BIN)");
}

static void Expect(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}

static void ExpectInvalidOrigin(string origin)
{
    try { using var client = new ApiClient(origin); }
    catch (ArgumentException) { return; }
    throw new Exception($"expected origin to be rejected: {origin}");
}

static async Task ExpectKind(Func<Task> call, ApiErrorKind kind, string what)
{
    try { await call(); }
    catch (ApiException e) when (e.Kind == kind) { return; }
    catch (ApiException e) { throw new Exception($"{what}: expected {kind}, got {e.Kind} ({e.Message})"); }
    throw new Exception($"{what}: expected {kind}, call succeeded");
}

static bool IsAlive(int pid)
{
    try { using var p = Process.GetProcessById(pid); return !p.HasExited; }
    catch (ArgumentException) { return false; }
}

static async Task<bool> WaitFor(Func<bool> condition)
{
    for (var i = 0; i < 100; i++)
    {
        if (condition()) return true;
        await Task.Delay(50);
    }
    return condition();
}

async Task<(BackendProcess Backend, ApiClient Client)> StartBackend()
{
    var home = Path.Combine(Path.GetTempPath(), $"harness-check-{Guid.NewGuid():N}");
    homes.Add(home);
    var backend = new BackendProcess(binary, home, developmentConsoleCodes: true);
    started.Add(backend);
    try { await backend.StartAsync(); }
    catch (InvalidOperationException e)
    {
        throw new Exception($"backend not running: {e.Message}\n{string.Join('\n', backend.LogSnapshot().TakeLast(15))}");
    }
    return (backend, new ApiClient(backend.Port!.Value));
}

async Task OriginValidation()
{
    using (var client = new ApiClient("HTTPS://EXAMPLE.COM:443/"))
        Expect(client.Origin == "https://example.com", $"unexpected normalized origin {client.Origin}");
    using (var client = new ApiClient(new Uri("https://example.com:8443/")))
        Expect(client.Origin == "https://example.com:8443", $"unexpected explicit port {client.Origin}");
    using (var client = new ApiClient("http://127.0.0.1:80/"))
        Expect(client.Origin == "http://127.0.0.1", $"unexpected IPv4 origin {client.Origin}");
    using (var client = new ApiClient("http://127.0.0.2:80"))
        Expect(client.Origin == "http://127.0.0.2", $"unexpected IPv4 loopback origin {client.Origin}");
    using (var client = new ApiClient("http://[::1]:8080/"))
        Expect(client.Origin == "http://[::1]:8080", $"unexpected IPv6 origin {client.Origin}");
    using (var client = new ApiClient("http://LOCALHOST:4100"))
        Expect(client.Origin == "http://localhost:4100", $"unexpected localhost origin {client.Origin}");

    foreach (var origin in new[]
    {
        "relative/path", "ftp://example.com", "http://loopback", "http://example.com", "http://user@example.com",
        "https://example.com/api", "https://example.com/?x=1", "https://example.com/#fragment",
        "http://192.0.2.1:80", "http://[2001:db8::1]:80", "https://bad host"
    })
        ExpectInvalidOrigin(origin);
    using var idnClient = new ApiClient("https://bücher.example:8443/");
    Expect(idnClient.Origin == "https://xn--bcher-kva.example:8443", $"unexpected IDN origin {idnClient.Origin}");
    using var pathClient = new ApiClient("http://127.0.0.1:1");
    foreach (var path in new[] { "api/runs", "//127.0.0.1:1/api/runs", "https://example.com/api/runs", "/\\example.com/api/runs" })
        await ExpectInvalidPath(() => pathClient.GetAsync(path));
}

static async Task ExpectInvalidPath(Func<Task<byte[]>> call)
{
    try { await call(); }
    catch (ArgumentException) { return; }
    throw new Exception("expected an invalid API path to be rejected before sending");
}

static int ReserveLoopbackPort()
{
    using var listener = new TcpListener(IPAddress.Loopback, 0);
    listener.Start();
    return ((IPEndPoint)listener.LocalEndpoint).Port;
}

async Task RedirectDoesNotForwardVerification()
{
    var firstPort = ReserveLoopbackPort();
    var secondPort = ReserveLoopbackPort();
    using var first = new HttpListener();
    using var second = new HttpListener();
    var firstOrigin = $"http://127.0.0.1:{firstPort}";
    var secondOrigin = $"http://127.0.0.1:{secondPort}";
    first.Prefixes.Add($"{firstOrigin}/");
    second.Prefixes.Add($"{secondOrigin}/");
    first.Start();
    second.Start();

    var forwardedBody = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    var secondServer = Task.Run(async () =>
    {
        try
        {
            var request = await second.GetContextAsync();
            using var reader = new StreamReader(request.Request.InputStream, request.Request.ContentEncoding);
            forwardedBody.TrySetResult(await reader.ReadToEndAsync());
            var response = Encoding.UTF8.GetBytes("{\"user\":{\"id\":\"id\",\"email\":\"redirect@example.com\",\"name\":\"Redirect\",\"instanceAdmin\":false,\"createdAt\":0}}");
            request.Response.ContentType = "application/json";
            request.Response.ContentLength64 = response.Length;
            await request.Response.OutputStream.WriteAsync(response);
            request.Response.Close();
        }
        catch (HttpListenerException) when (!second.IsListening) { }
        catch (ObjectDisposedException) when (!second.IsListening) { }
    });
    var firstServer = Task.Run(async () =>
    {
        var request = await first.GetContextAsync().WaitAsync(TimeSpan.FromSeconds(5));
        using var reader = new StreamReader(request.Request.InputStream, request.Request.ContentEncoding);
        var body = await reader.ReadToEndAsync();
        Expect(request.Request.HttpMethod == "POST" && body.Contains("\"code\":\"redirect-test-code\"", StringComparison.Ordinal),
            "verification request did not reach the first local endpoint");
        request.Response.StatusCode = 307;
        request.Response.RedirectLocation = $"{secondOrigin}/verify";
        request.Response.Close();
    });

    try
    {
        using var client = new ApiClient(firstOrigin);
        try { await client.VerifyAsync("redirect@example.com", "redirect-test-code"); }
        catch (ApiException e) when (e.Kind == ApiErrorKind.Server && e.Status == 307) { }
        await firstServer.WaitAsync(TimeSpan.FromSeconds(5));
        await Task.Delay(200);
        Expect(!forwardedBody.Task.IsCompleted, "verification POST body was forwarded to the redirect target");
    }
    finally
    {
        first.Stop();
        second.Stop();
        await firstServer;
        await secondServer;
    }
}

async Task RemoteOriginLiveBackend()
{
    var home = Path.Combine(Path.GetTempPath(), $"harness-check-{Guid.NewGuid():N}");
    homes.Add(home);
    var backend = new BackendProcess(binary, home, developmentConsoleCodes: true);
    started.Add(backend);
    try { await backend.StartAsync(); }
    catch (InvalidOperationException e)
    {
        throw new Exception($"backend not running: {e.Message}\n{string.Join('\n', backend.LogSnapshot().TakeLast(15))}");
    }

    using var client = new ApiClient($"http://localhost:{backend.Port!.Value}/");
    var health = await client.HealthAsync();
    Expect(health.Ok, "the origin constructor could not reach the real backend");
    const string email = "remote-origin@example.com";
    await Enroll(email, backend, client);
    var code = await RequestCode(email, backend, () => client.RequestCodeAsync(email));
    var user = await client.VerifyAsync(email, code);
    Expect(user.Email == email, $"origin constructor sign-in returned {user.Email}");
    Expect((await client.MeAsync()).User.Email == email, "origin constructor did not retain its session cookie");
}

async Task Enroll(string email, BackendProcess backend, ApiClient client)
{
    var start = new ProcessStartInfo(binary) { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
    foreach (var argument in new[] { "enroll", "--email", email, "--name", "Test User" }) start.ArgumentList.Add(argument);
    start.Environment.Clear();
    start.Environment["PATH"] = Environment.GetEnvironmentVariable("PATH") ?? "/usr/bin:/bin";
    start.Environment["HARNESS_HOME"] = backend.Home;
    start.Environment["HARNESS_ORIGIN"] = client.Origin;
    var (exitCode, output) = await RunOwnedProcess(start, TimeSpan.FromSeconds(15), "harness enroll command");
    Expect(exitCode == 0, $"harness enroll failed ({exitCode}): {string.Join(' ', output)}");
}

async Task<(int ExitCode, string[] Output)> RunOwnedProcess(ProcessStartInfo start, TimeSpan duration, string description)
{
    using var child = Process.Start(start) ?? throw new Exception($"could not start {description}");
    var stdout = child.StandardOutput.ReadToEndAsync();
    var stderr = child.StandardError.ReadToEndAsync();
    var completion = Task.WhenAll(stdout, stderr, child.WaitForExitAsync());
    using var timeout = new CancellationTokenSource(duration);
    try { await completion.WaitAsync(timeout.Token); }
    catch (OperationCanceledException error) when (timeout.IsCancellationRequested)
    {
        await StopChild(error);
        throw new TimeoutException($"{description} exceeded {duration.TotalSeconds:0.#} seconds", error);
    }
    catch (Exception error)
    {
        await StopChild(error);
        throw;
    }
    return (child.ExitCode, await Task.WhenAll(stdout, stderr));

    async Task StopChild(Exception originalError)
    {
        try
        {
            if (!child.HasExited) child.Kill(entireProcessTree: true);
            using var cleanupTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            await child.WaitForExitAsync(cleanupTimeout.Token);
            await Task.WhenAll(stdout, stderr).WaitAsync(cleanupTimeout.Token);
        }
        catch (Exception cleanupError)
        {
            throw new AggregateException(originalError, cleanupError);
        }
    }
}

async Task<string> RequestCode(string email, BackendProcess backend, Func<Task> request)
{
    var marker = $"email code for {email}: ";
    var code = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    void OnLine(string line)
    {
        var index = line.IndexOf(marker, StringComparison.Ordinal);
        if (index >= 0) code.TrySetResult(line[(index + marker.Length)..].Trim());
    }
    backend.LineReceived += OnLine;
    try
    {
        await request();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        return await code.Task.WaitAsync(timeout.Token);
    }
    finally { backend.LineReceived -= OnLine; }
}

async Task StartHealthStop()
{
    var (backend, client) = await StartBackend();
    var health = await client.HealthAsync();
    Expect(health.Ok, "health not ok");
    Expect(health.InstanceId.Length > 0, "empty instance id");
    Expect(backend.Health == health, "BackendProcess.Health differs from a fresh /api/health");

    var pid = backend.Pid ?? throw new Exception("no pid");
    backend.Stop();
    Expect(await WaitFor(() => !IsAlive(pid)), $"child {pid} still alive after Stop()");
}

async Task EmailSignInFlow()
{
    var (backend, client) = await StartBackend();
    const string email = "flow@example.com";
    await Enroll(email, backend, client);
    var code = await RequestCode(email, backend, () => client.RequestCodeAsync(email));
    var user = await client.VerifyAsync(email, code);
    Expect(user.Email == email, $"verify returned {user.Email}");

    var me = await client.MeAsync();
    Expect(me.User.Email == email, $"me returned {me.User.Email}");
    Expect(me.Session.Method == "email", $"session method {me.Session.Method}");

    var sessions = await client.SessionsAsync();
    Expect(sessions.Count == 1 && sessions[0].Current, $"expected one current session, got {sessions.Count}");

    await client.LogoutAsync();
    await ExpectKind(() => client.MeAsync(), ApiErrorKind.Unauthorized, "me() after logout");
}

async Task WrongCodeAndForbidden()
{
    var (backend, client) = await StartBackend();
    const string email = "errors@example.com";
    await Enroll(email, backend, client);
    var freshCode = await RequestCode(email, backend, () => client.RequestCodeAsync(email));

    var incorrectCode = (freshCode[0] == '9' ? "0" : ((char)(freshCode[0] + 1)).ToString()) + freshCode[1..];
    await ExpectKind(() => client.VerifyAsync(email, incorrectCode), ApiErrorKind.Unauthorized, "wrong code");
    Expect((await client.HealthAsync()).Ok, "backend should survive a rejected code");

    await client.VerifyAsync(email, freshCode);
    await ExpectKind(() => client.GetAsync("/api/runs"), ApiErrorKind.Forbidden, "non-admin GET /api/runs");
    await ExpectKind(() => client.GetAsync("/api/runs?filter=recent"), ApiErrorKind.Forbidden, "non-admin GET with query");
}

async Task KilledChild()
{
    var (backend, _) = await StartBackend();
    var exited = new TaskCompletionSource<string>();
    backend.Exited += reason => exited.TrySetResult(reason);
    var pid = backend.Pid ?? throw new Exception("no pid");
    Process.GetProcessById(pid).Kill(); // SIGKILL on Unix
    if (await Task.WhenAny(exited.Task, Task.Delay(5000)) != exited.Task)
        throw new Exception("Exited was not raised within 5 s of killing the child");
    Expect(backend.Pid is null, "Pid still set after unexpected exit");
}

