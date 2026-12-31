using System.ComponentModel;
using System.Runtime.CompilerServices;
using Harness.Core;

namespace Harness.Desktop;

public enum DesktopPhase { Disconnected, Connecting, SignedOut, Authenticating, Authenticated }

public sealed class DesktopSession : INotifyPropertyChanged, IDisposable
{
    ApiClient? client;
    CancellationTokenSource? activeRequest;
    DesktopPhase phase;
    string? origin;
    User? currentUser;
    string? errorMessage;
    IReadOnlyList<SessionInfo> sessions = Array.Empty<SessionInfo>();
    long generation;
    bool disposed;
    bool signOutPending;

    public event PropertyChangedEventHandler? PropertyChanged;
    public DesktopPhase Phase { get => phase; private set => Set(ref phase, value); }
    public string? Origin { get => origin; private set => Set(ref origin, value); }
    public User? CurrentUser { get => currentUser; private set => Set(ref currentUser, value); }
    public string? ErrorMessage { get => errorMessage; private set => Set(ref errorMessage, value); }
    public IReadOnlyList<SessionInfo> Sessions { get => sessions; private set => Set(ref sessions, value); }
    public bool SignOutPending { get => signOutPending; private set => Set(ref signOutPending, value); }
    public ApiClient? Client => client;
    public long Generation => generation;

    public bool ExpireIfCurrent(long expectedGeneration, ApiClient expectedClient)
    {
        if (!IsCurrent(expectedGeneration, expectedClient)) return false;
        var cleanClient = new ApiClient(expectedClient.Origin);
        AdvanceGeneration();
        ReplaceClient(cleanClient);
        ClearAccount();
        ErrorMessage = "Your session expired. Sign in again.";
        Phase = DesktopPhase.SignedOut;
        return true;
    }

    public async Task ConnectAsync(string serverOrigin, CancellationToken cancellationToken = default)
    {
        ThrowIfDisposed();
        var currentGeneration = AdvanceGeneration();
        ReplaceClient(null);
        ClearAccount();
        Origin = null;
        ErrorMessage = null;
        Phase = DesktopPhase.Connecting;

        ApiClient nextClient;
        try { nextClient = new ApiClient(serverOrigin); }
        catch (Exception error) when (error is ArgumentException or UriFormatException)
        {
            Phase = DesktopPhase.Disconnected;
            ErrorMessage = error.Message;
            return;
        }

        ReplaceClient(nextClient);
        var request = BeginRequest(cancellationToken);
        try
        {
            var health = await nextClient.HealthAsync(request.Token);
            if (!health.Ok || string.IsNullOrWhiteSpace(health.InstanceId) || string.IsNullOrWhiteSpace(health.Version))
                throw new InvalidDataException("The server did not return valid Harness health information.");
            if (!IsCurrent(currentGeneration, nextClient)) return;
            Origin = nextClient.Origin;
            Phase = DesktopPhase.SignedOut;
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested)
        {
            if (IsCurrent(currentGeneration, nextClient))
            {
                ReplaceClient(null);
                Origin = null;
                Phase = DesktopPhase.Disconnected;
            }
            throw;
        }
        catch (Exception error)
        {
            if (!IsCurrent(currentGeneration, nextClient)) return;
            ReplaceClient(null);
            Origin = null;
            ErrorMessage = error.Message;
            Phase = DesktopPhase.Disconnected;
        }
        finally { EndRequest(request); }
    }

    public async Task RequestCodeAsync(string email, CancellationToken cancellationToken = default)
    {
        ThrowIfDisposed();
        var currentClient = RequireClient(DesktopPhase.SignedOut);
        var currentGeneration = Generation;
        var request = BeginRequest(cancellationToken);
        ErrorMessage = null;
        Phase = DesktopPhase.Authenticating;
        try
        {
            await currentClient.RequestCodeAsync(email, request.Token);
            if (!IsCurrent(currentGeneration, currentClient)) return;
            Phase = DesktopPhase.SignedOut;
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested)
        {
            if (IsCurrent(currentGeneration, currentClient)) Phase = DesktopPhase.SignedOut;
            throw;
        }
        catch (Exception error)
        {
            if (!IsCurrent(currentGeneration, currentClient)) return;
            ErrorMessage = error.Message;
            Phase = DesktopPhase.SignedOut;
            throw;
        }
        finally { EndRequest(request); }
    }

    public async Task VerifyAsync(string email, string code, CancellationToken cancellationToken = default)
    {
        ThrowIfDisposed();
        var currentClient = RequireClient(DesktopPhase.SignedOut);
        var currentGeneration = Generation;
        var request = BeginRequest(cancellationToken);
        ErrorMessage = null;
        Phase = DesktopPhase.Authenticating;
        try
        {
            var user = await currentClient.VerifyAsync(email, code, request.Token);
            if (!IsCurrent(currentGeneration, currentClient)) return;
            var account = await currentClient.MeAsync(request.Token);
            if (!IsCurrent(currentGeneration, currentClient)) return;
            if (account.User.Id != user.Id)
                throw new InvalidDataException("The signed-in account did not match the verified email code.");
            var activeSessions = await currentClient.SessionsAsync(request.Token);
            if (!IsCurrent(currentGeneration, currentClient)) return;
            CurrentUser = account.User;
            Sessions = activeSessions;
            Phase = DesktopPhase.Authenticated;
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested)
        {
            ResetVerificationClient(currentGeneration, currentClient);
            throw;
        }
        catch (Exception error)
        {
            if (!IsCurrent(currentGeneration, currentClient)) return;
            ErrorMessage = error.Message;
            ResetVerificationClient(currentGeneration, currentClient);
            throw;
        }
        finally { EndRequest(request); }
    }

    public async Task BrowserSignInAsync(Func<Uri, CancellationToken, Task> openBrowser, CancellationToken cancellationToken = default)
    {
        ThrowIfDisposed();
        var currentClient = RequireClient(DesktopPhase.SignedOut);
        var currentGeneration = Generation;
        ApiClient? candidate = new(currentClient.Origin);
        var request = BeginRequest(cancellationToken);
        var token = request.Token;
        ErrorMessage = null;
        Phase = DesktopPhase.Authenticating;
        try
        {
            var approved = await candidate.BrowserLoginAsync(openBrowser, token);
            token.ThrowIfCancellationRequested();
            if (!IsCurrent(currentGeneration, currentClient)) return;
            if (!approved)
            {
                ErrorMessage = "Browser sign-in was denied.";
                Phase = DesktopPhase.SignedOut;
                return;
            }

            var account = await candidate.MeAsync(token);
            var activeSessions = await candidate.SessionsAsync(token);
            token.ThrowIfCancellationRequested();
            if (!IsCurrent(currentGeneration, currentClient)) return;
            ReplaceClient(candidate);
            candidate = null;
            CurrentUser = account.User;
            Sessions = activeSessions;
            Phase = DesktopPhase.Authenticated;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            if (IsCurrent(currentGeneration, currentClient)) Phase = DesktopPhase.SignedOut;
            throw;
        }
        catch (Exception error)
        {
            if (!IsCurrent(currentGeneration, currentClient)) return;
            ErrorMessage = error.Message;
            Phase = DesktopPhase.SignedOut;
        }
        finally
        {
            candidate?.Dispose();
            EndRequest(request);
        }
    }

    public async Task<bool> BrowserStepUpAsync(Func<Uri, CancellationToken, Task> openBrowser, CancellationToken cancellationToken = default)
    {
        ThrowIfDisposed();
        var currentClient = RequireClient(DesktopPhase.Authenticated);
        var currentGeneration = Generation;
        var request = BeginRequest(cancellationToken);
        var token = request.Token;
        ErrorMessage = null;
        try
        {
            Me before;
            try { before = await currentClient.MeAsync(token); }
            catch (ApiException error) when (error.Kind == ApiErrorKind.Unauthorized && !token.IsCancellationRequested &&
                IsCurrent(currentGeneration, currentClient))
            {
                ExpireIfCurrent(currentGeneration, currentClient);
                return false;
            }
            token.ThrowIfCancellationRequested();
            if (!IsCurrent(currentGeneration, currentClient)) return false;
            if (before.User.Id != CurrentUser?.Id || before.Session is not { Id.Length: > 0 })
                throw new InvalidDataException("The server did not confirm the signed-in session.");

            var approved = await currentClient.BrowserStepUpAsync(openBrowser, token);
            token.ThrowIfCancellationRequested();
            if (!IsCurrent(currentGeneration, currentClient)) return false;
            if (!approved)
            {
                ErrorMessage = "Browser verification was denied.";
                return false;
            }

            Me after;
            try { after = await currentClient.MeAsync(token); }
            catch (ApiException error) when (error.Kind == ApiErrorKind.Unauthorized && !token.IsCancellationRequested &&
                IsCurrent(currentGeneration, currentClient))
            {
                ExpireIfCurrent(currentGeneration, currentClient);
                return false;
            }
            token.ThrowIfCancellationRequested();
            if (!IsCurrent(currentGeneration, currentClient)) return false;
            if (after.User.Id != before.User.Id || after.Session is not { StepUpFresh: true, StepUpAt: not null } ||
                after.Session.Id != before.Session.Id)
                throw new InvalidDataException("The server did not confirm verification for this session.");
            return true;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested && IsCurrent(currentGeneration, currentClient))
        {
            throw;
        }
        catch (Exception error)
        {
            if (!IsCurrent(currentGeneration, currentClient)) return false;
            token.ThrowIfCancellationRequested();
            ErrorMessage = error.Message;
            return false;
        }
        finally { EndRequest(request); }
    }

    public async Task SignOutAsync(CancellationToken cancellationToken = default)
    {
        ThrowIfDisposed();
        if (client is null || Origin is null) return;
        var previousClient = client;
        var serverOrigin = Origin;
        var currentGeneration = AdvanceGeneration();
        var replacementClient = new ApiClient(serverOrigin);
        ReplaceClient(replacementClient, disposePrevious: false);
        ClearAccount();
        ErrorMessage = null;
        SignOutPending = true;
        Phase = DesktopPhase.SignedOut;
        var request = BeginRequest(cancellationToken);
        try { await previousClient.LogoutAsync(request.Token); }
        catch (Exception error) when (error is not StackOverflowException and not OutOfMemoryException)
        {
            if (generation == currentGeneration)
                ErrorMessage = $"Signed out on this device. The server could not confirm revocation: {error.Message}";
        }
        finally
        {
            previousClient.Dispose();
            EndRequest(request);
            SignOutPending = false;
        }
    }

    public void Disconnect()
    {
        ThrowIfDisposed();
        AdvanceGeneration();
        ReplaceClient(null);
        Origin = null;
        ClearAccount();
        ErrorMessage = null;
        Phase = DesktopPhase.Disconnected;
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        AdvanceGeneration();
        ReplaceClient(null);
        Origin = null;
        ClearAccount();
        ErrorMessage = null;
        Phase = DesktopPhase.Disconnected;
    }

    ApiClient RequireClient(DesktopPhase requiredPhase)
    {
        if (Phase != requiredPhase || client is null)
            throw new InvalidOperationException("Connect to a Harness server before continuing.");
        return client;
    }

    long AdvanceGeneration()
    {
        generation++;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Generation)));
        activeRequest?.Cancel();
        activeRequest?.Dispose();
        activeRequest = null;
        return generation;
    }

    CancellationTokenSource BeginRequest(CancellationToken cancellationToken)
    {
        activeRequest?.Cancel();
        activeRequest?.Dispose();
        return activeRequest = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
    }

    void EndRequest(CancellationTokenSource request)
    {
        if (ReferenceEquals(activeRequest, request)) activeRequest = null;
        request.Dispose();
    }

    bool IsCurrent(long requestedGeneration, ApiClient requestedClient) =>
        !disposed && generation == requestedGeneration && ReferenceEquals(client, requestedClient);

    void ReplaceClient(ApiClient? replacement, bool disposePrevious = true)
    {
        var previous = client;
        client = replacement;
        if (disposePrevious && !ReferenceEquals(previous, replacement)) previous?.Dispose();
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Client)));
    }

    void ClearAccount()
    {
        CurrentUser = null;
        Sessions = Array.Empty<SessionInfo>();
    }

    void ResetVerificationClient(long requestedGeneration, ApiClient requestedClient)
    {
        if (!IsCurrent(requestedGeneration, requestedClient)) return;
        var cleanClient = new ApiClient(requestedClient.Origin);
        AdvanceGeneration();
        ReplaceClient(cleanClient);
        ClearAccount();
        Phase = DesktopPhase.SignedOut;
    }

    void ThrowIfDisposed() => ObjectDisposedException.ThrowIf(disposed, this);

    void Set<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return;
        field = value;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    }
}
