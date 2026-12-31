using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Collections.Concurrent;
using System.Net.Http;
using System.Net.Http.Json;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Interactivity;
using Avalonia.Automation;
using Avalonia.Threading;
using Avalonia.VisualTree;
using Harness.Core;
using Harness.Desktop;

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

var binary = Environment.GetEnvironmentVariable("HARNESS_BIN") ?? LocateBinary();
var scenarios = new (string Name, Func<Task> Run)[]
{
    ("stalled-child-times-out-and-is-killed", StalledChildTimesOutAndIsKilled),
    ("email-session-account-and-logout", EmailSessionAccountAndLogout),
    ("browser-sign-in-and-step-up-cancel-deny-and-ignore-stale-callback", BrowserSignInAndStepUp),
    ("server-switch-discards-pending-connection", ServerSwitchDiscardsPendingConnection),
    ("server-switch-discards-queued-successful-connection", ServerSwitchDiscardsQueuedSuccessfulConnection),
    ("dispose-cancels-connection-without-stopping-backend", DisposeCancelsConnectionWithoutStoppingBackend),
    ("disposing-session-does-not-stop-real-backend", DisposingSessionDoesNotStopRealBackend),
    ("verify-cancel-after-cookie-rotates-authenticated-client", VerifyCancelAfterCookieRotatesAuthenticatedClient),
    ("native-form-clears-inputs-and-rejects-detached-actions", NativeFormClearsInputsAndRejectsDetachedActions),
    ("invalid-origin-clears-authenticated-client", InvalidOriginClearsAuthenticatedClient),
    ("invalid-health-is-not-connected", InvalidHealthIsNotConnected),
    ("task-number-decoding-preserves-wide-json-numbers", TaskNumberDecodingPreservesWideJsonNumbers),
};

var failed = false;
foreach (var (name, run) in scenarios)
{
    try
    {
        await run();
        Console.WriteLine($"PASS {name}");
    }
    catch (Exception error)
    {
        failed = true;
        Console.Error.WriteLine($"FAIL {name}: {error.Message}");
    }
}
return failed ? 1 : 0;

async Task StalledChildTimesOutAndIsKilled()
{
    var readyFile = Path.Combine(Path.GetTempPath(), $"harness-desktop-stall-{Guid.NewGuid():N}");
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

async Task BrowserSignInAndStepUp()
{
    using var fixture = WorkspaceFixture.Start();
    {
        using var session = new DesktopSession();
        using var browser = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false });
        using var loopback = new HttpClient();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var origin = $"http://localhost:{fixture.Ready.Port}";
        var email = fixture.Ready.OwnerEmail;
        await session.ConnectAsync(origin, deadline.Token);
        var originalClient = session.Client;
        using var codeClient = new ApiClient(origin);
        var codeRequest = codeClient.RequestCodeAsync(email, deadline.Token);
        var code = fixture.WaitForEmailCode(email);
        await codeRequest;
        browser.DefaultRequestHeaders.Add("Origin", origin);
        using var verified = await browser.PostAsJsonAsync(origin + "/api/auth/email/verify", new { email, code }, deadline.Token);
        verified.EnsureSuccessStatusCode();

        await DecideAndSignIn("deny");
        Expect(session.Phase == DesktopPhase.SignedOut && session.ErrorMessage == "Browser sign-in was denied." &&
            ReferenceEquals(session.Client, originalClient), "browser denial changed the signed-out client");

        using var cancel = CancellationTokenSource.CreateLinkedTokenSource(deadline.Token);
        var waiting = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var canceledLogin = session.BrowserSignInAsync((uri, _) =>
        {
            CheckAuthorizationUri(uri);
            waiting.SetResult();
            return Task.CompletedTask;
        }, cancel.Token);
        await waiting.Task.WaitAsync(deadline.Token);
        Expect(session.Phase == DesktopPhase.Authenticating, "browser sign-in did not wait for a callback");
        cancel.Cancel();
        await ExpectCanceled(canceledLogin);
        Expect(session.Phase == DesktopPhase.SignedOut && session.ErrorMessage is null &&
            ReferenceEquals(session.Client, originalClient), "canceling browser sign-in did not restore sign-in");

        var callbackSent = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var finishOpening = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var staleLogin = session.BrowserSignInAsync(async (uri, token) =>
        {
            var callback = await Decide(uri, "approve", token);
            using var connection = new TcpClient();
            await connection.ConnectAsync(callback.Host, callback.Port, token);
            await connection.GetStream().WriteAsync(Encoding.ASCII.GetBytes(
                $"GET {callback.PathAndQuery} HTTP/1.1\r\nHost: {callback.Authority}\r\nConnection: close\r\n\r\n"), token);
            callbackSent.SetResult();
            await finishOpening.Task.WaitAsync(deadline.Token);
        }, deadline.Token);
        try
        {
            await callbackSent.Task.WaitAsync(deadline.Token);
            await session.ConnectAsync(origin, deadline.Token);
            var newClient = session.Client;
            finishOpening.SetResult();
            await ExpectCanceled(staleLogin);
            Expect(session.Origin == origin && session.Phase == DesktopPhase.SignedOut && session.CurrentUser is null &&
                ReferenceEquals(session.Client, newClient), "an approved browser callback changed the reconnected session");
            await ExpectUnauthorized(() => session.Client!.MeAsync(deadline.Token));
        }
        finally { finishOpening.TrySetResult(); }

        await session.ConnectAsync(origin, deadline.Token);
        var signedOutClient = session.Client;
        await DecideAndSignIn("approve");
        Expect(session.Phase == DesktopPhase.Authenticated && session.CurrentUser?.Email == email &&
            session.Sessions.Any(activeSession => activeSession.Current) && !ReferenceEquals(session.Client, signedOutClient),
            $"browser approval did not transfer a fresh authenticated client: {session.ErrorMessage}");
        var nativeClient = session.Client!;
        var nativeAccount = await nativeClient.MeAsync(deadline.Token);
        Expect(nativeAccount.User.Email == email && nativeAccount.Session is { StepUpFresh: false, StepUpAt: null },
            "browser sign-in did not open a distinct native session without fresh verification");

        Task<HttpResponseMessage>? stepUpReturn = null;
        var denied = await session.BrowserStepUpAsync(async (uri, token) =>
        {
            var callback = await Decide(uri, "deny", token);
            stepUpReturn = loopback.GetAsync(callback, deadline.Token);
        }, deadline.Token);
        using (var returned = await (stepUpReturn ?? throw new Exception("step-up did not open the browser")))
            returned.EnsureSuccessStatusCode();
        Expect(!denied && session.ErrorMessage == "Browser verification was denied.", "browser verification denial was not reported");
        await ExpectNativeSessionUnchanged();

        using var stepUpCancel = CancellationTokenSource.CreateLinkedTokenSource(deadline.Token);
        var stepUpOpened = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var canceledStepUp = session.BrowserStepUpAsync((uri, _) =>
        {
            CheckAuthorizationUri(uri);
            stepUpOpened.SetResult();
            return Task.CompletedTask;
        }, stepUpCancel.Token);
        await stepUpOpened.Task.WaitAsync(deadline.Token);
        stepUpCancel.Cancel();
        await ExpectCanceled(canceledStepUp);
        Expect(session.ErrorMessage is null, "canceling browser verification reported an error");
        await ExpectNativeSessionUnchanged();

        Expect(await ApproveAndStepUp(), $"browser verification did not confirm the native session: {session.ErrorMessage}");
        var steppedUp = await nativeClient.MeAsync(deadline.Token);
        Expect(ReferenceEquals(session.Client, nativeClient) && steppedUp.Session.Id == nativeAccount.Session.Id &&
            steppedUp.Session.Method == nativeAccount.Session.Method && steppedUp.Session is { StepUpFresh: true, StepUpAt: not null },
            "passkey verification did not freshen the same native session");
        Expect(!await ApproveAndStepUp(staleConfirmation: true) &&
            session.ErrorMessage == "The server did not confirm verification for this session." &&
            session.Phase == DesktopPhase.Authenticated && ReferenceEquals(session.Client, nativeClient),
            "a redeemed callback reported success without fresh confirmation from the server");

        var stepUpApproved = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var staleStepUp = session.BrowserStepUpAsync(async (uri, token) =>
        {
            _ = fixture.ApproveDesktopStepUp(CheckAuthorizationUri(uri));
            stepUpApproved.SetResult();
            await Task.Delay(Timeout.InfiniteTimeSpan, token);
        }, deadline.Token);
        await stepUpApproved.Task.WaitAsync(deadline.Token);
        using var replacementServer = new FixedResponseServer("""{"ok":true,"instanceId":"other","version":"check"}""");
        await session.ConnectAsync(replacementServer.Origin, deadline.Token);
        Expect(!await staleStepUp.WaitAsync(deadline.Token) && session.Origin == replacementServer.Origin &&
            session.Phase == DesktopPhase.SignedOut &&
            session.CurrentUser is null && session.ErrorMessage is null && !ReferenceEquals(session.Client, nativeClient),
            "a stale browser verification changed the newly connected session");

        await session.ConnectAsync(origin, deadline.Token);
        var expiryCodeRequest = session.RequestCodeAsync(email, deadline.Token);
        var expiryCode = fixture.WaitForEmailCode(email);
        await expiryCodeRequest;
        await session.VerifyAsync(email, expiryCode, deadline.Token);
        fixture.Send("unauthorized-next-me");
        fixture.WaitFor("unauthorized-me-armed");
        var expiredClient = session.Client;
        var openedAfterExpiry = false;
        Expect(!await session.BrowserStepUpAsync((_, _) =>
        {
            openedAfterExpiry = true;
            return Task.CompletedTask;
        }, deadline.Token) && session.Phase == DesktopPhase.SignedOut && session.CurrentUser is null &&
            session.Sessions.Count == 0 && !ReferenceEquals(session.Client, expiredClient) &&
            session.ErrorMessage == "Your session expired. Sign in again." && !openedAfterExpiry,
            "an authoritative unauthorized session check did not expire the native session");

        async Task<bool> ApproveAndStepUp(bool staleConfirmation = false)
        {
            Task<HttpResponseMessage>? returnRequest = null;
            var confirmed = await session.BrowserStepUpAsync((uri, _) =>
            {
                var callback = fixture.ApproveDesktopStepUp(CheckAuthorizationUri(uri), staleConfirmation);
                returnRequest = loopback.GetAsync(callback, deadline.Token);
                return Task.CompletedTask;
            }, deadline.Token);
            using var returned = await (returnRequest ?? throw new Exception("step-up did not open the browser"));
            returned.EnsureSuccessStatusCode();
            return confirmed;
        }

        async Task ExpectNativeSessionUnchanged()
        {
            Expect(session.Phase == DesktopPhase.Authenticated && session.CurrentUser?.Email == email &&
                ReferenceEquals(session.Client, nativeClient) &&
                (await nativeClient.MeAsync(deadline.Token)).Session == nativeAccount.Session,
                "denying or canceling browser verification changed the signed-in session");
        }

        async Task DecideAndSignIn(string decision)
        {
            Task<HttpResponseMessage>? returnRequest = null;
            await session.BrowserSignInAsync(async (uri, token) =>
            {
                var callback = await Decide(uri, decision, token);
                returnRequest = loopback.GetAsync(callback, deadline.Token);
            }, deadline.Token);
            using var returned = await (returnRequest ?? throw new Exception(session.ErrorMessage ?? "sign-in did not open the browser"));
            returned.EnsureSuccessStatusCode();
        }

        async Task<Uri> Decide(Uri uri, string decision, CancellationToken token)
        {
            var id = CheckAuthorizationUri(uri);
            using var response = await browser.PostAsJsonAsync($"{origin}/api/auth/desktop/requests/{id}/{decision}", new { }, token);
            Expect(response.StatusCode == HttpStatusCode.Found, $"browser {decision} failed: HTTP {response.StatusCode}");
            return response.Headers.Location ?? throw new Exception("browser decision did not return a loopback callback");
        }

        string CheckAuthorizationUri(Uri uri)
        {
            var prefix = origin + "/#/desktop/authorize/";
            Expect(uri.OriginalString.StartsWith(prefix, StringComparison.Ordinal), "the opener received a different authorization origin");
            return uri.OriginalString[prefix.Length..];
        }

        async Task ExpectCanceled(Task operation)
        {
            try { await operation.WaitAsync(deadline.Token); }
            catch (OperationCanceledException) when (!deadline.IsCancellationRequested) { return; }
            throw new Exception("browser authorization did not observe cancellation");
        }
    }
}

async Task EmailSessionAccountAndLogout()
{
    var backend = await StartBackend();
    try
    {
        using var session = new DesktopSession();
        await session.ConnectAsync($"http://localhost:{backend.Port}");
        Expect(session.Phase == DesktopPhase.SignedOut, "a healthy backend should be signed out");
        Expect(session.Origin == $"http://localhost:{backend.Port}", "the connected origin should be visible");

        const string email = "desktop-check@example.com";
        await Enroll(backend, email);
        var issuedCode = await RequestCode(backend, email, () => session.RequestCodeAsync(email));
        Expect(session.Phase == DesktopPhase.SignedOut, "requesting a code should not authenticate the user");
        var failedAttemptClient = session.Client;
        var rejected = false;
        var invalidCode = issuedCode == "000000" ? "000001" : "000000";
        try { await session.VerifyAsync(email, invalidCode); }
        catch (ApiException error) when (error.Kind == ApiErrorKind.Unauthorized) { rejected = true; }
        Expect(rejected, "an invalid email code was accepted");
        Expect(session.Phase == DesktopPhase.SignedOut && session.CurrentUser is null, "a rejected code changed the account state");
        Expect(!ReferenceEquals(failedAttemptClient, session.Client), "a rejected sign-in retained its cookie container");
        var loginCode = await RequestCode(backend, email, () => session.RequestCodeAsync(email));
        await session.VerifyAsync(email, loginCode);
        Expect(session.Phase == DesktopPhase.Authenticated, "a valid code should authenticate the session");
        Expect(session.CurrentUser?.Email == email, "the authenticated account should be visible");
        Expect(session.Sessions.Count == 1 && session.Sessions[0].Current, "the current session should be listed");
        var firstSessionId = session.Sessions[0].Id;

        using var separateClient = new ApiClient(session.Origin!);
        await ExpectUnauthorized(() => separateClient.MeAsync());

        var client = session.Client ?? throw new Exception("signed-in session has no API client");
        await ExpectUnauthorized(() => separateClient.ListRunsAsync());
        var runsForbidden = false;
        try { await client.ListRunsAsync(); }
        catch (ApiException error) when (error.Kind == ApiErrorKind.Forbidden) { runsForbidden = true; }
        Expect(runsForbidden, "the Zig backend exposed runs to an ordinary member");
        var seed = new ProcessStartInfo("bun") { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
        seed.ArgumentList.Add("-e");
        seed.ArgumentList.Add("""
            import { Database } from "bun:sqlite";
            using db = new Database(process.argv[1], { strict: true });
            db.transaction(() => {
              db.query("UPDATE users SET instance_admin = 1 WHERE email = ?").run(process.argv[2]);
              db.query("INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES (?, ?, ?, ?, ?, ?)")
                .run("zig-desktop-run", "local-fixture", "/fixture/zig-repo", "Fixture run", "failed", Date.now());
            })();
            """);
        seed.ArgumentList.Add(Path.Combine(backend.Home, "harness.db"));
        seed.ArgumentList.Add(email);
        var (seedExit, seedOutput) = await RunOwnedProcess(seed, TimeSpan.FromSeconds(10), "Zig run seed");
        Expect(seedExit == 0, $"could not seed the private Zig run fixture: {string.Join(' ', seedOutput)}");
        Expect((await client.ListRunsAsync()).Single() ==
            new RunSummary("zig-desktop-run", "local-fixture", "/fixture/zig-repo", "failed"),
            "the Zig backend run was not decoded from its canonical list");
        var runDetail = await client.GetRunDetailAsync("zig-desktop-run");
        Expect(runDetail.Run.Id == "zig-desktop-run" && runDetail.Run.Prompt == "Fixture run" &&
            runDetail.Run.State == "failed" && runDetail.Events.Length == 0,
            "Zig run detail was not decoded from the current backend");
        await ExpectUnauthorized(() => separateClient.GetRunDetailAsync("zig-desktop-run"));
        Console.WriteLine("PASS zig-native-runs-list-contract");

        await session.SignOutAsync();
        Expect(session.Phase == DesktopPhase.SignedOut, "sign out should clear local account state");
        Expect(session.CurrentUser is null && session.Sessions.Count == 0, "sign out should clear account data");

        var nextCode = await RequestCode(backend, email, () => session.RequestCodeAsync(email));
        await session.VerifyAsync(email, nextCode);
        Expect(session.Sessions.All(activeSession => activeSession.Id != firstSessionId),
            "successful sign out left its old server session active");
        var oldClient = session.Client ?? throw new Exception("signed-in session has no API client");
        backend.Stop();
        await session.SignOutAsync();
        Expect(session.Phase == DesktopPhase.SignedOut && session.CurrentUser is null, "unconfirmed sign out retained account state");
        Expect(!ReferenceEquals(oldClient, session.Client), "unconfirmed sign out retained the old cookie container");
        Expect(session.ErrorMessage?.Contains("could not confirm revocation", StringComparison.Ordinal) == true,
            "unconfirmed server logout was presented as a success");
        var oldClientDisposed = false;
        try { await oldClient.MeAsync(); }
        catch (ObjectDisposedException) { oldClientDisposed = true; }
        Expect(oldClientDisposed, "the old authenticated client remained usable after sign out");
    }
    finally { backend.Stop(); }
}

async Task ServerSwitchDiscardsPendingConnection()
{
    using var slowServer = new DelayedHealthServer();
    var backend = await StartBackend();
    try
    {
        using var session = new DesktopSession();
        var oldConnection = session.ConnectAsync(slowServer.Origin);
        await slowServer.RequestReceived.WaitAsync(TimeSpan.FromSeconds(5));
        await session.ConnectAsync($"http://127.0.0.1:{backend.Port}");
        slowServer.CancelPendingResponse();
        var canceled = false;
        try { await oldConnection; }
        catch (OperationCanceledException) { canceled = true; }
        Expect(canceled, "switching servers did not cancel the old connection");
        Expect(session.Origin == $"http://127.0.0.1:{backend.Port}", "the late response replaced the selected backend");
        Expect(session.Phase == DesktopPhase.SignedOut, "the late response changed the selected backend state");
    }
    finally { backend.Stop(); }
}

async Task ServerSwitchDiscardsQueuedSuccessfulConnection()
{
    using var successfulServer = new FixedResponseServer("{\"ok\":true,\"instanceId\":\"queued\",\"version\":\"check\"}");
    var backend = await StartBackend();
    try
    {
        using var session = new DesktopSession();
        using var context = new QueuedSynchronizationContext();
        var previousContext = SynchronizationContext.Current;
        Task oldConnection;
        try
        {
            SynchronizationContext.SetSynchronizationContext(context);
            oldConnection = session.ConnectAsync(successfulServer.Origin);
        }
        finally { SynchronizationContext.SetSynchronizationContext(previousContext); }

        await successfulServer.ResponseSent.WaitAsync(TimeSpan.FromSeconds(5));
        await context.PostReceived.WaitAsync(TimeSpan.FromSeconds(5));
        await session.ConnectAsync($"http://127.0.0.1:{backend.Port}");
        var selectedClient = session.Client;
        context.RunQueued();
        await oldConnection;

        Expect(session.Origin == $"http://127.0.0.1:{backend.Port}", "the queued successful response replaced the selected backend");
        Expect(session.Phase == DesktopPhase.SignedOut, "the queued successful response changed the selected backend state");
        Expect(ReferenceEquals(session.Client, selectedClient), "the queued successful response replaced the selected backend cookie client");
    }
    finally { backend.Stop(); }
}

async Task DisposeCancelsConnectionWithoutStoppingBackend()
{
    using var slowServer = new DelayedHealthServer();
    var session = new DesktopSession();
    var connection = session.ConnectAsync(slowServer.Origin);
    await slowServer.RequestReceived.WaitAsync(TimeSpan.FromSeconds(5));
    session.Dispose();
    slowServer.CancelPendingResponse();
    var canceled = false;
    try { await connection; }
    catch (OperationCanceledException) { canceled = true; }
    Expect(canceled, "disposing did not cancel the connection request");
    Expect(session.Phase == DesktopPhase.Disconnected, "disposing should disconnect the local session");
}

async Task DisposingSessionDoesNotStopRealBackend()
{
    var backend = await StartBackend();
    try
    {
        var pid = backend.Process.Pid ?? throw new Exception("backend has no process ID");
        var session = new DesktopSession();
        await session.ConnectAsync($"http://localhost:{backend.Port}");
        session.Dispose();
        Expect(IsAlive(pid), "disposing the desktop session stopped the remote backend");
        using var client = new ApiClient($"http://localhost:{backend.Port}");
        Expect((await client.HealthAsync()).Ok, "the backend did not remain available after desktop session disposal");
    }
    finally { backend.Stop(); }
}

async Task NativeFormClearsInputsAndRejectsDetachedActions()
{
    var firstBackend = await StartBackend();
    TestBackend? secondBackend = null;
    try
    {
        secondBackend = await StartBackend();
        const string email = "native-form@example.com";
        await Enroll(firstBackend, email);
        Avalonia.AppBuilder.Configure<App>().UseHeadless(new AvaloniaHeadlessPlatformOptions()).SetupWithoutStarting();
        using var relay = new ApiRelay($"http://localhost:{firstBackend.Port}", delayMe: false, delayLogout: true);
        var window = new MainWindow();
        window.Show();
        FindTextBox(window, "Server address").Text = relay.Origin;
        Dispatcher.UIThread.RunJobs();
        Click(window, "Connect");
        WaitForUi(() => FindTextBlock(window, "Connected server") is not null, "first server did not connect");

        Expect(FindButton(window, "Sign in with browser").IsEnabled, "browser sign-in was unavailable on the sign-in form");
        Expect(window.GetVisualDescendants().OfType<Button>().Count(button =>
            AutomationProperties.GetName(button)?.StartsWith("Sign in ", StringComparison.Ordinal) == true) == 1,
            "a second browser sign-in action bypassed desktop authorization");
        FindTextBox(window, "Email address").Text = email;
        var issuedCodeTask = RequestCode(firstBackend, email, () => Task.CompletedTask);
        Click(window, "Request email code");
        Expect(!FindButton(window, "Request email code").IsEnabled,
            "duplicate email-code submissions stayed enabled while authentication was pending");
        var codeEntry = issuedCodeTask.GetAwaiter().GetResult();
        WaitForUi(() => FindButton(window, "Request email code").IsEnabled, "email form did not return after requesting a code");
        var staleEmailInput = FindTextBox(window, "Email address");
        var staleRequestButton = FindButton(window, "Request email code");
        var staleVerifyButton = FindButton(window, "Verify and sign in");
        FindTextBox(window, "Verification code").Text = codeEntry;
        Click(window, "Verify and sign in");
        WaitForUi(() => FindButtonOrNull(window, "Sign out") is not null, "email sign-in did not reach the account view");

        Click(window, "Sign out");
        relay.LogoutRequestReceived.WaitAsync(TimeSpan.FromSeconds(5)).GetAwaiter().GetResult();
        Dispatcher.UIThread.RunJobs();
        Expect(HasText(window, "Signing out…"), "the native form did not show the pending sign-out state");
        Expect(!FindButton(window, "Change server").IsEnabled, "server switching stayed enabled while revocation was pending");
        Expect(!FindButton(window, "Request email code").IsEnabled, "authentication stayed enabled while revocation was pending");
        FindButton(window, "Change server").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        FindButton(window, "Request email code").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Expect(HasText(window, "Signing out…"), "a duplicate native action canceled the pending revocation");
        relay.ReleaseLogout();
        WaitForUi(() => FindTextBoxOrNull(window, "Email address") is not null &&
            FindButtonOrNull(window, "Change server") is { IsEnabled: true }, "sign out did not return to sign-in");
        Expect(FindTextBlock(window, "Error") is null, "successful revocation was shown as a failure");
        Expect(FindTextBox(window, "Email address").Text == "", "sign out retained the previous email address");
        Expect(FindTextBox(window, "Verification code").Text is null or "", "sign out retained the previous verification code");
        Click(window, "Change server");
        staleEmailInput.Text = "late-value@example.com";
        Dispatcher.UIThread.RunJobs();
        staleRequestButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        staleVerifyButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Expect(!HasText(window, "Connect to a Harness server before continuing."),
            "a detached action ran against the disconnected session");
        FindTextBox(window, "Server address").Text = $"http://localhost:{secondBackend.Port}";
        Dispatcher.UIThread.RunJobs();
        Click(window, "Connect");
        WaitForUi(() => FindTextBlock(window, "Connected server") is not null, "second server did not connect");
        Expect(FindTextBox(window, "Email address").Text == "", "old email was carried into the new server");
        var newCodeValue = FindTextBox(window, "Verification code").Text ?? "";
        Expect(newCodeValue.Length == 0, $"new server's verification field was nonempty (length {newCodeValue.Length})");
        Expect(FindButtonOrNull(window, "Sign out") is null, "a detached account action changed the new server session");
        Expect(FindTextBlock(window, "Error") is null, "a detached verification action reached the new server");
        window.Close();
        CheckRunsView(secondBackend.Port);
        Console.WriteLine("PASS native-runs-refresh-and-session-isolation");
        CheckRunCreation(secondBackend.Port);
        Console.WriteLine("PASS native-run-creation-step-up-draft-and-session-isolation");
        WorkspaceCheck.Run();
        Console.WriteLine("PASS native-workspace-selects-granted-projects-and-rejects-stale-actions");
    }
    finally
    {
        secondBackend?.Stop();
        firstBackend.Stop();
    }
}

void CheckRunsView(int otherPort)
{
    using var fixture = WorkspaceFixture.Start();
    using var loopback = new HttpClient(new HttpClientHandler { UseProxy = false });
    Task<HttpResponseMessage>? returnRequest = null;
    var browserOpens = 0;
    Func<Uri, CancellationToken, Task> openBrowser = (uri, token) =>
    {
        if (++browserOpens == 1) return Task.CompletedTask;
        var callback = fixture.ApproveDesktopStepUp(uri.Fragment.Split('/').Last());
        returnRequest = loopback.GetAsync(callback, token);
        return Task.CompletedTask;
    };
    var window = (MainWindow)(Activator.CreateInstance(typeof(MainWindow),
        System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic,
        binder: null, args: [openBrowser], culture: null) ?? throw new Exception("could not create Runs check window"));
    window.Show();
    try
    {
        Connect(fixture.Ready.Port);
        SignIn(fixture.Ready.GranteeEmail);
        Expect(FindButtonOrNull(window, "Runs") is null, "an ordinary member could open the Runs view");
        Click(window, "Sign out");
        WaitForUi(() => FindButtonOrNull(window, "Request email code") is { IsEnabled: true }, "sign-out did not complete");
        SignIn(fixture.Ready.OwnerEmail);
        Click(window, "Runs");
        WaitForUi(() => HasText(window, "No runs yet."), "a new fixture did not show an empty Runs list");

        Command("seed-runs", "runs-seeded");
        Click(window, "Refresh runs");
        const string row = "completed · local-fixture\n/fixture/desktop-repo\nRun ID desktop-check-run";
        WaitForUi(() => HasText(window, row), "the Runs list did not show the persisted Bun run");
        Click(window, "View run desktop-check-run");
        WaitForUi(() => HasText(window, "Fixture run"), "completed run detail did not open");
        Expect(!FindButton(window, "Cancel run").IsVisible, "a completed run could be canceled");

        fixture.Send("start-desktop-run");
        var started = fixture.WaitForPumping("desktop-run-started");
        var id = started.GetProperty("id").GetString() ?? throw new Exception("fixture did not return a run ID");
        Expect(started.GetProperty("state").GetString() == "running", "fixture did not start a live run");
        Click(window, "Refresh runs");
        WaitForUi(() => HasText(window, "Fixture run") &&
            FindButtonOrNull(window, $"View run {id}") is { IsEffectivelyEnabled: true },
            "refresh did not preserve the selected run and show the new one");

        Command("hold-run-detail", "run-detail-armed");
        var oldRun = FindButton(window, $"View run {id}");
        Click(window, $"View run {id}");
        var heldDetail = fixture.WaitForPumping("run-detail-held");
        Expect(heldDetail.GetProperty("status").GetInt32() == 200 && HasText(window, "Loading run detail…"),
            "fixture did not hold an authorized detail response");
        Click(window, "Workspace");
        Command("release-run-detail", "run-detail-released");
        oldRun.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Click(window, "Runs");
        WaitForUi(() => FindButtonOrNull(window, $"View run {id}") is { IsEffectivelyEnabled: true },
            "Runs did not return after navigation");
        Expect(ReferenceEquals(oldRun, FindButton(window, $"View run {id}")) && HasText(window, "Disposable cancellation check"),
            "same-session navigation replaced the Runs view or discarded the authorized detail");

        WaitForUi(() => HasText(window, "Disposable cancellation check") &&
            HasText(window, "Disposable fixture run is waiting.") &&
            FindButtonOrNull(window, "Cancel run") is { IsVisible: true, IsEffectivelyEnabled: true },
            "live run details did not show the fixture prompt, event and cancellation action");
        Command("fail-next-runs", "run-read-failure-armed");
        Click(window, "Refresh runs");
        WaitForUi(() => oldRun.IsEffectivelyEnabled && HasText(window, "Disposable cancellation check") &&
            FindControl<TextBlock>(window, "Runs status").Text?.Contains("Showing the last loaded runs.") == true,
            "a transient list failure cleared the last successful list or detail");
        Command("fail-next-run-detail", "run-read-failure-armed");
        Click(window, "Refresh runs");
        WaitForUi(() => HasText(window, "Disposable cancellation check") &&
            FindControl<TextBlock>(window, "Runs status").Text?.Contains($"Showing the last loaded detail for run {id}.") == true,
            "a transient detail failure cleared the selected run");
        Expect(!FindButton(window, "Cancel run").IsEnabled, "cancellation became available using stale detail");
        Click(window, "Refresh runs");
        WaitForUi(() => FindButton(window, "Cancel run").IsEffectivelyEnabled, "the fresh detail did not restore cancellation");
        Click(window, "Cancel run");
        WaitForUi(() => HasText(window, "Verify your identity before canceling this run."),
            "the cancellation step-up requirement did not reach the Runs view");
        Expect(fixture.WaitForPumping("desktop-run-kill").GetProperty("status").GetInt32() == 403,
            "the real backend did not require step-up for cancellation");
        Click(window, "Verify identity in browser");
        WaitForUi(() => browserOpens == 1 && FindButton(window, "Cancel verification").IsVisible,
            "browser verification did not open");
        Click(window, "Cancel verification");
        WaitForUi(() => HasText(window, "Identity verification canceled."), "verification did not cancel");
        Click(window, "Verify identity in browser");
        WaitForUi(() => HasText(window, "Identity verified. Choose Cancel run again."),
            "browser callback did not verify the current native session");
        WaitForUi(() => returnRequest is { IsCompletedSuccessfully: true }, "the run step-up loopback callback did not return");
        using var callbackResponse = returnRequest?.Result;
        Expect(callbackResponse?.IsSuccessStatusCode == true, "the run step-up loopback callback failed");
        fixture.Send("desktop-run-status");
        var verified = fixture.WaitForPumping("desktop-run-status");
        Expect(verified.GetProperty("state").GetString() == "running" &&
            verified.GetProperty("killRequests").GetInt32() == 1,
            "browser verification retried cancellation without an explicit user click");

        Click(window, "Cancel run");
        Expect(fixture.WaitForPumping("desktop-run-kill").GetProperty("status").GetInt32() == 200,
            "the backend did not accept the explicit cancellation retry");
        fixture.Send("wait-desktop-run-end");
        var canceled = fixture.WaitForPumping("desktop-run-status");
        Expect(canceled.GetProperty("state").GetString() == "killed" &&
            canceled.GetProperty("reason").GetString() == "killed_by_user" &&
            canceled.GetProperty("killRequests").GetInt32() == 2,
            "the real fixture run did not terminate with the expected cancellation receipt");
        WaitForUi(() => HasText(window, "Run cancellation requested.") &&
            FindButton(window, "Refresh runs").IsEffectivelyEnabled,
            "the cancellation acknowledgement did not appear");
        Click(window, "Refresh runs");
        WaitForUi(() => HasText(window, "Reason killed_by_user") && !FindButton(window, "Cancel run").IsVisible,
            "refresh did not preserve the canceled run detail and disable cancellation");

        var revokedStatus = FindControl<TextBlock>(window, "Runs status");
        Command("revoke-runs", "runs-permission-updated");
        Click(window, "Refresh runs");
        WaitForUi(() => HasText(window, "This account no longer has access to runs."),
            "the Runs view did not report permission loss");
        Expect(string.IsNullOrEmpty(revokedStatus.Text) && !HasText(window, row) && !HasText(window, "Disposable cancellation check"),
            "permission loss retained the old view or protected run details");

        Command("restore-runs", "runs-permission-updated");
        Command("hold-runs", "runs-armed");
        Click(window, "Refresh runs");
        var held = fixture.WaitForPumping("runs-held");
        var oldRefresh = FindButton(window, "Refresh runs");
        var oldStatus = FindControl<TextBlock>(window, "Runs status");
        Expect(held.GetProperty("status").GetInt32() == 200 && HasText(window, "Loading runs…"),
            "the fixture did not hold an authorized request with the loading state visible");
        Click(window, "Change server");
        Expect(string.IsNullOrEmpty(oldStatus.Text), "the previous origin retained its Runs status");
        Connect(otherPort);
        Command("release-runs", "runs-released");
        oldRefresh.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Dispatcher.UIThread.RunJobs();
        Expect(FindButtonOrNull(window, "Runs") is null && !HasText(window, row),
            "a stale Runs response or detached refresh reached the new origin");
    }
    finally { window.Close(); }

    void Command(string action, string receipt)
    {
        fixture.Send(action);
        fixture.WaitForPumping(receipt);
    }

    void Connect(int port)
    {
        FindTextBox(window, "Server address").Text = $"http://localhost:{port}";
        Click(window, "Connect");
        WaitForUi(() => FindTextBlock(window, "Connected server") is not null, "Runs check did not connect");
    }

    void SignIn(string email)
    {
        FindTextBox(window, "Email address").Text = email;
        Click(window, "Request email code");
        var code = fixture.WaitForEmailCode(email);
        WaitForUi(() => FindButtonOrNull(window, "Verify and sign in") is { IsEnabled: true }, "the Runs sign-in form did not return");
        FindTextBox(window, "Verification code").Text = code;
        Click(window, "Verify and sign in");
        WaitForUi(() => FindButtonOrNull(window, "Workspace") is not null, "the Runs account did not sign in");
    }
}

void CheckRunCreation(int otherPort)
{
    using var fixture = WorkspaceFixture.Start();
    using var loopback = new HttpClient(new HttpClientHandler { UseProxy = false });
    Task<HttpResponseMessage>? returnRequest = null;
    var browserOpens = 0;
    Func<Uri, CancellationToken, Task> openBrowser = (uri, token) =>
    {
        if (++browserOpens == 1) return Task.CompletedTask;
        var callback = fixture.ApproveDesktopStepUp(uri.Fragment.Split('/').Last());
        returnRequest = loopback.GetAsync(callback, token);
        return Task.CompletedTask;
    };
    var window = (MainWindow)(Activator.CreateInstance(typeof(MainWindow),
        System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic,
        binder: null, args: [openBrowser], culture: null) ?? throw new Exception("could not create run creation check window"));
    window.Show();
    try
    {
        FindTextBox(window, "Server address").Text = $"http://localhost:{fixture.Ready.Port}";
        Click(window, "Connect");
        WaitForUi(() => FindTextBlock(window, "Connected server") is not null, "run creation did not connect");
        FindTextBox(window, "Email address").Text = fixture.Ready.OwnerEmail;
        Click(window, "Request email code");
        var code = fixture.WaitForEmailCode(fixture.Ready.OwnerEmail);
        WaitForUi(() => FindButtonOrNull(window, "Verify and sign in") is { IsEnabled: true }, "sign-in form did not return");
        FindTextBox(window, "Verification code").Text = code;
        Click(window, "Verify and sign in");
        WaitForUi(() => FindButtonOrNull(window, "Runs") is not null, "fixture did not sign in as instance admin");
        Click(window, "Runs");
        WaitForUi(() => FindButtonOrNull(window, "New run") is { IsEnabled: true }, "run creation was unavailable to the admin");
        Command("seed-runs", "runs-seeded");
        Click(window, "Refresh runs");
        WaitForUi(() => FindButtonOrNull(window, "View run desktop-check-run") is { IsEffectivelyEnabled: true }, "the existing run did not load");
        Click(window, "View run desktop-check-run");
        WaitForUi(() => HasText(window, "Fixture run") && FindButton(window, "New run").IsEnabled, "the previous run detail did not load");
        Click(window, "New run");
        var agent = FindControl<ComboBox>(window, "Agent");
        WaitForUi(() => agent.IsEffectivelyEnabled && agent.ItemCount > 0, "linked run agents did not load");
        Expect(agent.Items.OfType<RunAgent>().Single().Id == "desktop-fixture",
            "an installed but unlinked or a linked but uninstalled agent could be selected");
        agent.SelectedIndex = 0;
        var model = FindControl<AutoCompleteBox>(window, "Model (optional)");
        Expect(model.ItemsSource?.OfType<string>().Single() == "fixture-model", "published agent model was unavailable");
        var repo = FindTextBox(window, "Repository path on server");
        var prompt = FindTextBox(window, "Prompt");
        var start = FindButton(window, "Start run");
        const string draft = "Disposable native run creation check\nPreserve the draft.";
        prompt.Text = draft;
        model.Text = "fixture-model";
        repo.Text = "relative/repo";
        Click(window, "Start run");
        Expect(HasText(window, "Enter an absolute repository path on the Harness server, starting with /.") && CreateCount() == 0,
            "the relative path reached the server");

        repo.Text = fixture.Ready.RunRepo;
        Click(window, "Start run");
        Expect(CreationReceipt(403).GetProperty("requests").GetInt32() == 1, "the native start did not reach the protected route");
        WaitForUi(() => HasText(window, "Verify your identity before starting this run."), "creation did not show the step-up challenge");
        Click(window, "Verify run creation in browser");
        WaitForUi(() => browserOpens == 1 && FindButton(window, "Cancel run creation verification").IsVisible,
            "run creation verification did not open the browser");
        Click(window, "Cancel run creation verification");
        WaitForUi(() => HasText(window, "Identity verification canceled."), "run creation verification did not cancel");
        Expect(DraftRetained() && CreateCount() == 1, "canceling verification discarded or submitted the draft");

        Click(window, "Verify run creation in browser");
        WaitForUi(() => HasText(window, "Identity verified. Choose Start run again."), "verification did not return to the draft");
        WaitForUi(() => returnRequest is { IsCompletedSuccessfully: true }, "run creation callback did not return");
        using var callback = returnRequest?.Result;
        Expect(callback?.IsSuccessStatusCode == true && DraftRetained() && CreateCount() == 1,
            "verification discarded or submitted the draft");

        Command("halt-desktop-starts", "desktop-starts-updated");
        Click(window, "Start run");
        CreationReceipt(409);
        WaitForUi(() => FindControl<TextBlock>(window, "Run creation status").Text?.Contains("halted") == true,
            "run creation did not show the backend refusal");
        Expect(DraftRetained() && start.IsEffectivelyEnabled, "backend refusal discarded the draft or blocked the retry");
        Click(window, "Workspace");
        start.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Expect(CreateCount() == 2, "a detached start action reached the server");
        Click(window, "Runs");
        Expect(DraftRetained() && ReferenceEquals(start, FindButton(window, "Start run")) &&
            FindControl<TextBlock>(window, "Run creation status").Text?.Contains("halted") == true,
            "normal navigation discarded the draft or the refusal status");
        Command("resume-desktop-starts", "desktop-starts-updated");
        Command("fail-next-runs", "run-read-failure-armed");
        Command("fail-next-run-detail", "run-read-failure-armed");
        Click(window, "Start run");
        var id = CreationReceipt(201).GetProperty("id").GetString();
        WaitForUi(() => FindControl<TextBlock>(window, "Runs status").Text is { } result &&
            result.Contains("Run created.") && result.Contains("Could not load runs.") && result.Contains("Could not load run details.") &&
            HasText(window, "Fixture run") && FindButtonOrNull(window, "View run desktop-check-run") is { IsEnabled: true },
            "failed reads after the confirmed write cleared the previous list or detail or lost the creation receipt");
        Click(window, "Refresh runs");
        WaitForUi(() => HasText(window, draft) && HasText(window, "Model fixture-model") &&
            HasText(window, "Disposable fixture run executed.") &&
            FindButtonOrNull(window, $"View run {id}") is { IsEnabled: true },
            "the created run did not open its persisted detail and event");
        Expect(string.IsNullOrEmpty(prompt.Text) && string.IsNullOrEmpty(repo.Text) && string.IsNullOrEmpty(model.Text),
            "the confirmed run retained draft fields");

        Click(window, "New run");
        WaitForUi(() => agent.IsEffectivelyEnabled && agent.ItemCount == 1, "the agent list did not reload");
        agent.SelectedIndex = 0;
        repo.Text = fixture.Ready.RunRepo;
        prompt.Text = "Run reply held during server switch";
        Command("hold-run-creation", "run-creation-armed");
        Click(window, "Start run");
        var heldId = CreationReceipt(201).GetProperty("id").GetString();
        Click(window, "Workspace");
        Click(window, "Runs");
        Expect(ReferenceEquals(start, FindButton(window, "Start run")) && !start.IsEnabled &&
            prompt.Text == "Run reply held during server switch", "navigation dropped the in-flight submission guard or draft");
        start.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Expect(CreateCount() == 4, "a duplicate creation reached the backend while the first receipt was pending");
        Click(window, "Change server");
        Expect(string.IsNullOrEmpty(prompt.Text) && string.IsNullOrEmpty(repo.Text), "the old view retained its draft after replacement");
        FindTextBox(window, "Server address").Text = $"http://localhost:{otherPort}";
        Click(window, "Connect");
        WaitForUi(() => FindTextBlock(window, "Connected server") is not null, "the replacement server did not connect");
        Command("release-run-creation", "run-creation-released");
        start.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Dispatcher.UIThread.RunJobs();
        Expect(CreateCount() == 4 && FindButtonOrNull(window, "Runs") is null &&
            FindButtonOrNull(window, $"View run {heldId}") is null && !HasText(window, "Run created."),
            "a stale submit or confirmation affected the replacement session");

        bool DraftRetained() => prompt.Text == draft && repo.Text == fixture.Ready.RunRepo &&
            model.Text == "fixture-model" && agent.SelectedItem is RunAgent { Id: "desktop-fixture" };
    }
    finally { window.Close(); }

    void Command(string action, string receipt)
    {
        fixture.Send(action);
        fixture.WaitForPumping(receipt);
    }

    int CreateCount()
    {
        fixture.Send("desktop-run-create-count");
        return fixture.WaitForPumping("desktop-run-create-count").GetProperty("requests").GetInt32();
    }

    JsonElement CreationReceipt(int status)
    {
        var receipt = fixture.WaitForPumping("desktop-run-created");
        Expect(receipt.GetProperty("status").GetInt32() == status, $"run creation did not return HTTP {status}");
        return receipt;
    }
}

async Task InvalidOriginClearsAuthenticatedClient()
{
    var backend = await StartBackend();
    try
    {
        using var session = new DesktopSession();
        await session.ConnectAsync($"http://localhost:{backend.Port}");
        const string email = "invalid-origin@example.com";
        await Enroll(backend, email);
        var code = await RequestCode(backend, email, () => session.RequestCodeAsync(email));
        await session.VerifyAsync(email, code);
        var authenticatedClient = session.Client ?? throw new Exception("authenticated session has no client");

        await session.ConnectAsync("http://remote.example.invalid");
        Expect(session.Phase == DesktopPhase.Disconnected, "invalid replacement origin did not disconnect the session");
        Expect(session.Client is null && session.CurrentUser is null, "invalid replacement origin retained account or client state");
        var disposed = false;
        try { await authenticatedClient.MeAsync(); }
        catch (ObjectDisposedException) { disposed = true; }
        Expect(disposed, "invalid replacement origin left the old authenticated client usable");
    }
    finally { backend.Stop(); }
}

async Task InvalidHealthIsNotConnected()
{
    using var server = new FixedResponseServer("{\"ok\":true}");
    using var session = new DesktopSession();
    await session.ConnectAsync(server.Origin);
    Expect(session.Phase == DesktopPhase.Disconnected, "incomplete health data was treated as a Harness backend");
    Expect(!string.IsNullOrWhiteSpace(session.ErrorMessage), "invalid backend response should explain the failure");
}

async Task TaskNumberDecodingPreservesWideJsonNumbers()
{
    const string task = "{\"id\":\"task-wide\",\"orgId\":\"org-wide\",\"projectId\":\"project-wide\",\"number\":2147483648,\"parentId\":null,\"title\":\"Wide number\",\"description\":\"\",\"status\":\"todo\",\"rank\":1,\"assigneeId\":null,\"holderId\":null,\"assignee\":null,\"holder\":null,\"checkedOutAt\":null,\"estimateMinutes\":null,\"createdBy\":\"member-wide\",\"createdAt\":0,\"updatedAt\":0}";
    using (var server = new FixedResponseServer(task))
    using (var client = new ApiClient(server.Origin))
    {
        var moved = await client.MoveTaskAsync("task-wide", "todo");
        Expect(moved.Number == 2147483648d, "a valid wide JavaScript task number was not preserved");
    }

    using (var server = new FixedResponseServer(task.Replace("2147483648", "1e1000", StringComparison.Ordinal)))
    using (var client = new ApiClient(server.Origin))
    {
        var rejected = false;
        try { await client.MoveTaskAsync("task-wide", "todo"); }
        catch (ApiException error) when (error.Kind == ApiErrorKind.Decoding) { rejected = true; }
        Expect(rejected, "a non-finite task number was accepted");
    }
}

async Task VerifyCancelAfterCookieRotatesAuthenticatedClient()
{
    var backend = await StartBackend();
    using var relay = new ApiRelay($"http://localhost:{backend.Port}");
    try
    {
        using var session = new DesktopSession();
        await session.ConnectAsync(relay.Origin);
        const string email = "cancel-after-cookie@example.com";
        await Enroll(backend, email);
        var code = await RequestCode(backend, email, () => session.RequestCodeAsync(email));
        var cookieClient = session.Client ?? throw new Exception("connected session has no client");
        using var cancellation = new CancellationTokenSource();
        var verification = session.VerifyAsync(email, code, cancellation.Token);
        await relay.MeResponseReady.WaitAsync(TimeSpan.FromSeconds(10));
        Expect(session.Phase == DesktopPhase.Authenticating, "verification left its pending state before /me completed");

        cancellation.Cancel();
        var canceled = false;
        try { await verification; }
        catch (OperationCanceledException) { canceled = true; }
        relay.DiscardHeldMeResponse();
        Expect(canceled, "canceling the delayed /me response did not cancel verification");
        Expect(session.Phase == DesktopPhase.SignedOut && session.CurrentUser is null,
            "canceled verification retained the authenticated account");
        Expect(!ReferenceEquals(cookieClient, session.Client), "canceled verification retained the cookie client");
        await ExpectUnauthorized(() => session.Client!.MeAsync());
    }
    finally
    {
        relay.DiscardHeldMeResponse();
        backend.Stop();
    }
}

async Task<TestBackend> StartBackend()
{
    var home = Path.Combine(Path.GetTempPath(), $"harness-desktop-check-{Guid.NewGuid():N}");
    var backend = new BackendProcess(binary, home, developmentConsoleCodes: true);
    try { await backend.StartAsync(); }
    catch
    {
        backend.Stop();
        if (Directory.Exists(home)) Directory.Delete(home, recursive: true);
        throw;
    }
    return new TestBackend(backend, home);
}

async Task Enroll(TestBackend backend, string email, string? serverOrigin = null)
{
    var start = new ProcessStartInfo(binary) { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
    start.ArgumentList.Add("enroll");
    start.ArgumentList.Add("--email");
    start.ArgumentList.Add(email);
    start.ArgumentList.Add("--name");
    start.ArgumentList.Add("Desktop Check");
    start.Environment.Clear();
    start.Environment["PATH"] = Environment.GetEnvironmentVariable("PATH") ?? "/usr/bin:/bin";
    start.Environment["HARNESS_HOME"] = backend.Home;
    start.Environment["HARNESS_ORIGIN"] = serverOrigin ?? $"http://localhost:{backend.Port}";
    var (exitCode, output) = await RunOwnedProcess(start, TimeSpan.FromSeconds(15), "enrollment command");
    Expect(exitCode == 0, $"enrollment failed: {string.Join(' ', output)}");
}

async Task<(int ExitCode, string[] Output)> RunOwnedProcess(ProcessStartInfo start, TimeSpan duration, string description)
{
    using var process = Process.Start(start) ?? throw new Exception($"could not start {description}");
    var stdout = process.StandardOutput.ReadToEndAsync();
    var stderr = process.StandardError.ReadToEndAsync();
    var completion = Task.WhenAll(stdout, stderr, process.WaitForExitAsync());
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

    return (process.ExitCode, await Task.WhenAll(stdout, stderr));

    async Task StopChild(Exception originalError)
    {
        try
        {
            if (!process.HasExited) process.Kill(entireProcessTree: true);
            using var cleanupTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            await process.WaitForExitAsync(cleanupTimeout.Token);
            await Task.WhenAll(stdout, stderr).WaitAsync(cleanupTimeout.Token);
        }
        catch (Exception cleanupError)
        {
            throw new AggregateException(originalError, cleanupError);
        }
    }
}

async Task<string> RequestCode(TestBackend backend, string email, Func<Task> request)
{
    var marker = $"email code for {email}: ";
    var code = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    void OnLine(string line)
    {
        if (line.Contains(marker, StringComparison.Ordinal))
            code.TrySetResult(line[(line.IndexOf(marker, StringComparison.Ordinal) + marker.Length)..].Trim());
    }
    backend.Process.LineReceived += OnLine;
    try
    {
        await request().ConfigureAwait(false);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        return await code.Task.WaitAsync(timeout.Token).ConfigureAwait(false);
    }
    finally { backend.Process.LineReceived -= OnLine; }
}

static string LocateBinary()
{
    for (var directory = new DirectoryInfo(Environment.CurrentDirectory); directory is not null; directory = directory.Parent)
    {
        var candidate = Path.Combine(directory.FullName, "zig", "zig-out", "bin", OperatingSystem.IsWindows() ? "harness.exe" : "harness");
        if (File.Exists(candidate)) return candidate;
    }
    throw new FileNotFoundException("Build zig/zig-out/bin/harness or set HARNESS_BIN.");
}

static void Expect(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}

static async Task ExpectUnauthorized(Func<Task> action)
{
    try { await action(); }
    catch (ApiException error) when (error.Kind == ApiErrorKind.Unauthorized) { return; }
    throw new Exception("a separate client inherited the authenticated session cookie");
}

static bool IsAlive(int pid)
{
    try { using var process = Process.GetProcessById(pid); return !process.HasExited; }
    catch (ArgumentException) { return false; }
}

static void WaitForUi(Func<bool> condition, string message)
{
    var started = Stopwatch.StartNew();
    while (!condition())
    {
        Dispatcher.UIThread.RunJobs();
        if (started.Elapsed > TimeSpan.FromSeconds(10)) throw new TimeoutException(message);
        Thread.Sleep(20);
    }
}

static TextBox FindTextBox(Window window, string name) => FindControl<TextBox>(window, name);
static TextBox? FindTextBoxOrNull(Window window, string name) =>
    window.GetVisualDescendants().OfType<TextBox>().FirstOrDefault(control => AutomationProperties.GetName(control) == name);
static Button FindButton(Window window, string name) => FindControl<Button>(window, name);
static Button? FindButtonOrNull(Window window, string name) =>
    window.GetVisualDescendants().OfType<Button>().FirstOrDefault(control => AutomationProperties.GetName(control) == name);

static T FindControl<T>(Window window, string name) where T : Control =>
    window.GetVisualDescendants().OfType<T>().Single(control => AutomationProperties.GetName(control) == name);

static TextBlock? FindTextBlock(Window window, string name) =>
    window.GetVisualDescendants().OfType<TextBlock>().FirstOrDefault(control => AutomationProperties.GetName(control) == name);

static bool HasText(Window window, string text) =>
    window.GetVisualDescendants().OfType<TextBlock>().Any(control => control.Text == text);

static void Click(Window window, string name) => FindButton(window, name).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));

sealed record TestBackend(BackendProcess Process, string Home)
{
    public int Port => Process.Port ?? throw new InvalidOperationException("backend has no port");
    public void Stop()
    {
        Process.Stop();
        if (Directory.Exists(Home)) Directory.Delete(Home, recursive: true);
    }
}

sealed class DelayedHealthServer : IDisposable
{
    readonly HttpListener listener = new();
    readonly TaskCompletionSource received = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly int port;
    readonly Task response;
    bool cancelResponse;
    Exception? listenerCloseError;
    public string Origin => $"http://127.0.0.1:{port}";
    public Task RequestReceived => received.Task;

    public DelayedHealthServer()
    {
        port = CheckHelpers.ReservePort();
        listener.Prefixes.Add($"{Origin}/");
        listener.Start();
        response = RespondAsync();
    }

    public void Release() => released.TrySetResult();
    public void CancelPendingResponse()
    {
        cancelResponse = true;
        Release();
    }

    async Task RespondAsync()
    {
        try
        {
            var context = await listener.GetContextAsync();
            received.TrySetResult();
            await released.Task;
            if (!cancelResponse)
                await CheckHelpers.Write(context, "{\"ok\":true,\"instanceId\":\"delayed\",\"version\":\"check\"}");
        }
        catch (HttpListenerException error) when (!listener.IsListening) { listenerCloseError = error; }
        catch (ObjectDisposedException error) when (!listener.IsListening) { listenerCloseError = error; }
    }

    public void Dispose()
    {
        CancelPendingResponse();
        listener.Close();
        if (!response.Wait(TimeSpan.FromSeconds(5))) throw new TimeoutException("delayed health server did not stop");
        response.GetAwaiter().GetResult();
        if (!RequestReceived.IsCompleted)
            throw new InvalidOperationException("the health request never reached the delayed server", listenerCloseError);
        if (listenerCloseError is not null)
            throw new InvalidOperationException("delayed health server failed before closing", listenerCloseError);
    }
}

sealed class FixedResponseServer : IDisposable
{
    readonly HttpListener listener = new();
    readonly Task response;
    readonly TaskCompletionSource received = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly TaskCompletionSource responseSent = new(TaskCreationOptions.RunContinuationsAsynchronously);
    Exception? listenerCloseError;
    public string Origin { get; }
    public Task ResponseSent => responseSent.Task;

    public FixedResponseServer(string body)
    {
        var port = CheckHelpers.ReservePort();
        Origin = $"http://127.0.0.1:{port}";
        listener.Prefixes.Add($"{Origin}/");
        listener.Start();
        response = RespondAsync(body);
    }

    async Task RespondAsync(string body)
    {
        try
        {
            var context = await listener.GetContextAsync();
            received.TrySetResult();
            await CheckHelpers.Write(context, body);
            responseSent.TrySetResult();
        }
        catch (HttpListenerException error) when (!listener.IsListening) { listenerCloseError = error; }
        catch (ObjectDisposedException error) when (!listener.IsListening) { listenerCloseError = error; }
    }

    public void Dispose()
    {
        listener.Close();
        if (!response.Wait(TimeSpan.FromSeconds(5))) throw new TimeoutException("fixed response server did not stop");
        if (!received.Task.IsCompleted)
            throw new InvalidOperationException("the request never reached the fixed response server", listenerCloseError);
        response.GetAwaiter().GetResult();
    }
}

sealed class QueuedSynchronizationContext : SynchronizationContext, IDisposable
{
    readonly ConcurrentQueue<(SendOrPostCallback Callback, object? State)> callbacks = new();
    readonly TaskCompletionSource posted = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public Task PostReceived => posted.Task;

    public override void Post(SendOrPostCallback callback, object? state)
    {
        callbacks.Enqueue((callback, state));
        posted.TrySetResult();
    }

    public void RunQueued()
    {
        var previousContext = Current;
        SetSynchronizationContext(this);
        try
        {
            while (callbacks.TryDequeue(out var callback)) callback.Callback(callback.State);
        }
        finally { SetSynchronizationContext(previousContext); }
    }

    public void Dispose() => RunQueued();
}

sealed class ApiRelay : IDisposable
{
    readonly HttpListener listener = new();
    readonly HttpClient forwarder = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false });
    readonly ConcurrentBag<Task> requests = [];
    readonly Task accepting;
    readonly TaskCompletionSource meResponseReady = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly TaskCompletionSource releaseMeResponse = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly TaskCompletionSource logoutRequestReceived = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly TaskCompletionSource releaseLogout = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly string backendOrigin;
    readonly bool delayMe;
    readonly bool delayLogout;
    int delayedMe;
    int discardMe;
    bool listenerStopped;
    public string Origin { get; }
    public Task MeResponseReady => meResponseReady.Task;
    public Task LogoutRequestReceived => logoutRequestReceived.Task;

    public ApiRelay(string backendOrigin, bool delayMe = true, bool delayLogout = false)
    {
        this.backendOrigin = backendOrigin;
        this.delayMe = delayMe;
        this.delayLogout = delayLogout;
        var port = CheckHelpers.ReservePort();
        Origin = $"http://localhost:{port}";
        listener.Prefixes.Add($"{Origin}/");
        listener.Start();
        accepting = AcceptAsync();
    }

    public void DiscardHeldMeResponse()
    {
        Interlocked.Exchange(ref discardMe, 1);
        releaseMeResponse.TrySetResult();
    }

    public void ReleaseLogout() => releaseLogout.TrySetResult();

    async Task AcceptAsync()
    {
        while (listener.IsListening)
        {
            try { requests.Add(ForwardAsync(await listener.GetContextAsync().ConfigureAwait(false))); }
            catch (HttpListenerException) when (!listener.IsListening) { listenerStopped = true; }
            catch (ObjectDisposedException) when (!listener.IsListening) { listenerStopped = true; }
            if (listenerStopped) return;
        }
        listenerStopped = true;
    }

    async Task ForwardAsync(HttpListenerContext incoming)
    {
        if (incoming.Request.Url?.AbsolutePath == "/api/auth/logout" && delayLogout)
        {
            logoutRequestReceived.TrySetResult();
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            await releaseLogout.Task.WaitAsync(timeout.Token);
        }
        var target = new Uri(new Uri(backendOrigin), incoming.Request.RawUrl ?? "/");
        using var request = new HttpRequestMessage(new HttpMethod(incoming.Request.HttpMethod), target);
        request.Headers.TryAddWithoutValidation("Origin", backendOrigin);
        if (incoming.Request.Headers["Cookie"] is { } cookie)
            request.Headers.TryAddWithoutValidation("Cookie", cookie);
        if (incoming.Request.HasEntityBody)
        {
            using var memory = new MemoryStream();
            await incoming.Request.InputStream.CopyToAsync(memory);
            request.Content = new ByteArrayContent(memory.ToArray());
            if (incoming.Request.ContentType is { } contentType)
                request.Content.Headers.TryAddWithoutValidation("Content-Type", contentType);
        }

        using var response = await forwarder.SendAsync(request, HttpCompletionOption.ResponseHeadersRead);
        var body = await response.Content.ReadAsByteArrayAsync();
        if (delayMe && incoming.Request.Url?.AbsolutePath == "/api/auth/me" && Interlocked.CompareExchange(ref delayedMe, 1, 0) == 0)
        {
            if (response.StatusCode != HttpStatusCode.OK)
                throw new InvalidOperationException("the delayed /me request did not carry the verification cookie");
            meResponseReady.TrySetResult();
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            await releaseMeResponse.Task.WaitAsync(timeout.Token);
            if (Volatile.Read(ref discardMe) == 1)
            {
                incoming.Response.Close();
                return;
            }
        }

        incoming.Response.StatusCode = (int)response.StatusCode;
        if (response.Content.Headers.ContentType is { } type)
            incoming.Response.ContentType = type.ToString();
        if (response.Headers.TryGetValues("Set-Cookie", out var cookies))
            foreach (var setCookie in cookies) incoming.Response.AppendHeader("Set-Cookie", setCookie);
        incoming.Response.ContentLength64 = body.Length;
        await incoming.Response.OutputStream.WriteAsync(body);
        incoming.Response.Close();
    }

    public void Dispose()
    {
        DiscardHeldMeResponse();
        ReleaseLogout();
        listener.Close();
        if (!accepting.Wait(TimeSpan.FromSeconds(5))) throw new TimeoutException("API relay accept loop did not stop");
        accepting.GetAwaiter().GetResult();
        if (!listenerStopped) throw new InvalidOperationException("API relay listener stopped without reporting closure");
        var pending = Task.WhenAll(requests.ToArray());
        if (!pending.Wait(TimeSpan.FromSeconds(5))) throw new TimeoutException("API relay requests did not stop");
        pending.GetAwaiter().GetResult();
        forwarder.Dispose();
    }
}

static class CheckHelpers
{
    public static int ReservePort()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        return ((IPEndPoint)listener.LocalEndpoint).Port;
    }

    public static async Task Write(HttpListenerContext context, string body)
    {
        var bytes = Encoding.UTF8.GetBytes(body);
        context.Response.ContentType = "application/json";
        context.Response.ContentLength64 = bytes.Length;
        await context.Response.OutputStream.WriteAsync(bytes);
        context.Response.Close();
    }
}
