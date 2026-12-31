import Foundation
import HarnessKit
import Observation

enum ServerConnectionMode: String, Sendable {
    case localManaged
    case remote
}

@MainActor @Observable
final class AppModel {
    private static let onboardingKey = "harness.macos.onboarding.completed"
    private static let modeKey = "harness.macos.server.mode"
    private static let remoteOriginKey = "harness.macos.remote.origin"

    let backend: BackendProcess
    private(set) var client: APIClient?
    private(set) var me: Me? {
        didSet {
            if oldValue?.user.id != me?.user.id || oldValue?.session.id != me?.session.id ||
                oldValue?.user.instanceAdmin != me?.user.instanceAdmin {
                resetNewRun()
            }
        }
    }
    private(set) var newRun = NewRunDraft()

    func resetNewRun() {
        newRun.isPresented = false
        newRun = NewRunDraft()
    }
    private(set) var sessions: [SessionInfo] = []
    private(set) var loading = false
    private(set) var errorMessage: String?
    private(set) var authorizingInBrowser = false
    private(set) var sessionGeneration: UInt64 = 0
    private(set) var onboardingCompleted: Bool
    private(set) var serverMode: ServerConnectionMode
    private(set) var remoteOrigin: String
    private var refreshGeneration: UInt64 = 0
    private var authorizationTask: Task<Void, Never>?
    private var authorizationID = UUID()

    init(backend: BackendProcess = BackendProcess(), client: APIClient? = nil, defaults: UserDefaults = .standard) {
        self.backend = backend
        self.client = client
        self.onboardingCompleted = client != nil || defaults.bool(forKey: Self.onboardingKey)
        let savedMode = defaults.string(forKey: Self.modeKey).flatMap(ServerConnectionMode.init(rawValue:))
        self.serverMode = savedMode ?? .localManaged
        self.remoteOrigin = defaults.string(forKey: Self.remoteOriginKey) ?? "https://"
        backend.onReplacement = { [weak self] port in self?.backendReplaced(port: port) }
    }

    func beginTermination() -> UInt64 {
        cancelBrowserAuthorization()
        refreshGeneration &+= 1
        sessionGeneration &+= 1
        loading = false
        return backend.beginTermination()
    }

    func backendReplaced(port: Int) {
        guard serverMode == .localManaged, !backend.terminationRequested else { return }
        cancelBrowserAuthorization()
        refreshGeneration &+= 1
        sessionGeneration &+= 1
        clearSession()
        loading = false
        let rebound: APIClient
        if let current = client {
            guard current.origin == "http://localhost:\(port)" else {
                client = nil
                errorMessage = "The replacement backend changed origin; sign in again."
                return
            }
            rebound = current
        } else {
            rebound = APIClient(port: port)
            client = rebound
        }
        errorMessage = nil
        let generation = sessionGeneration
        Task { [weak self] in await self?.refresh(ifCurrent: rebound, generation: generation) }
    }

    var orgs: [Org] { me?.orgs ?? [] }

    func boot() async {
        guard !backend.terminationRequested, onboardingCompleted, client == nil else { return }
        if serverMode == .remote {
            guard (try? DesktopAuthorization.validateIssuer(remoteOrigin)) != nil else {
                reopenOnboarding()
                return
            }
            client = APIClient(origin: remoteOrigin)
            sessionGeneration &+= 1
            return
        }
        let generation = sessionGeneration
        let lifecycleGeneration = backend.lifecycleGeneration
        await backend.start()
        guard !backend.terminationRequested, backend.lifecycleGeneration == lifecycleGeneration,
              client == nil, sessionGeneration == generation else { return }
        if case .running(let port) = backend.state {
            client = APIClient(port: port)
            sessionGeneration &+= 1
        }
    }

    func useLocalServer(defaults: UserDefaults = .standard) async {
        cancelBrowserAuthorization()
        serverMode = .localManaged
        onboardingCompleted = true
        defaults.set(true, forKey: Self.onboardingKey)
        defaults.set(ServerConnectionMode.localManaged.rawValue, forKey: Self.modeKey)
        clearSession()
        client = nil
        sessionGeneration &+= 1
        await boot()
    }

    func connectRemote(origin: String, defaults: UserDefaults = .standard) async throws {
        let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try DesktopAuthorization.validateIssuer(trimmed)
        let generation = sessionGeneration
        let lifecycleGeneration = backend.lifecycleGeneration
        func checkCurrent() throws {
            guard !backend.terminationRequested, backend.lifecycleGeneration == lifecycleGeneration,
                  sessionGeneration == generation else { throw CancellationError() }
        }
        try checkCurrent()
        let probe = APIClient(origin: trimmed)
        let status = try await probe.onboardingStatus()
        try checkCurrent()
        guard status.instanceId != backend.health?.instanceId else {
            throw APIError.transport("This server is already managed by the app. Keep using the local server.")
        }
        guard await backend.stopVerified() else {
            throw APIError.transport(backend.shutdownWarning ?? "The local backend did not stop.")
        }
        try checkCurrent()
        cancelBrowserAuthorization()
        refreshGeneration &+= 1
        loading = false
        errorMessage = nil
        clearSession()
        remoteOrigin = probe.origin
        serverMode = .remote
        onboardingCompleted = true
        defaults.set(true, forKey: Self.onboardingKey)
        defaults.set(ServerConnectionMode.remote.rawValue, forKey: Self.modeKey)
        defaults.set(probe.origin, forKey: Self.remoteOriginKey)
        client = probe
        sessionGeneration &+= 1
    }

    func reopenOnboarding() {
        onboardingCompleted = false
    }

    func restartBackend() async {
        guard !backend.terminationRequested else { return }
        let lifecycleGeneration = backend.lifecycleGeneration
        guard await backend.stopVerified() else {
            errorMessage = backend.shutdownWarning ?? "The backend did not stop, so it was not restarted."
            return
        }
        guard !backend.terminationRequested, backend.lifecycleGeneration == lifecycleGeneration else { return }
        cancelBrowserAuthorization()
        let shutdownWarning = backend.shutdownWarning
        // The old cookie belongs to the old process's database; start clean.
        clearSession()
        client = nil
        sessionGeneration &+= 1
        errorMessage = shutdownWarning
        await boot()
    }

    func refresh() async {
        guard let client else { return }
        await refresh(ifCurrent: client, generation: sessionGeneration)
    }

    func refresh(ifCurrent client: APIClient, generation: UInt64) async {
        guard isCurrent(client, generation: generation) else { return }
        refreshGeneration &+= 1
        let requestGeneration = refreshGeneration
        loading = true
        errorMessage = nil
        defer { if refreshGeneration == requestGeneration { loading = false } }
        do {
            async let freshMe = client.me()
            async let freshSessions = client.sessions()
            let (account, accountSessions) = try await (freshMe, freshSessions)
            guard isCurrent(client, generation: generation),
                  refreshGeneration == requestGeneration else { return }
            if me != account { sessionGeneration &+= 1 }
            me = account
            sessions = accountSessions
        } catch APIError.unauthorized {
            guard isCurrent(client, generation: generation),
                  refreshGeneration == requestGeneration else { return }
            clearSession()
            sessionGeneration &+= 1
        } catch {
            guard isCurrent(client, generation: generation),
                  refreshGeneration == requestGeneration else { return }
            errorMessage = error.localizedDescription
        }
    }

    func revoke(_ session: SessionInfo) async {
        guard let client else { return }
        let generation = sessionGeneration
        do {
            try await client.revokeSession(id: session.id)
            guard isCurrent(client, generation: generation) else { return }
            await refresh(ifCurrent: client, generation: generation)
        } catch {
            guard isCurrent(client, generation: generation) else { return }
            errorMessage = error.localizedDescription
        }
    }

    func signOut() async {
        cancelBrowserAuthorization()
        guard let oldClient = client else { return }
        refreshGeneration &+= 1
        clearSession()
        let replacement: APIClient?
        if serverMode == .remote {
            replacement = APIClient(origin: remoteOrigin)
        } else if case .running(let port) = backend.state {
            replacement = APIClient(port: port)
        } else {
            replacement = nil
        }
        client = replacement
        sessionGeneration &+= 1
        let generation = sessionGeneration
        loading = false
        errorMessage = nil
        do {
            try await oldClient.logout()
        } catch APIError.unauthorized {
            // already signed out on the server
        } catch {
            guard self.client === replacement, sessionGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    func isCurrent(_ client: APIClient, generation: UInt64) -> Bool {
        self.client === client && sessionGeneration == generation
    }

    func signInInBrowser(openBrowser: @escaping @Sendable (URL) throws -> Void) async {
        guard !backend.terminationRequested, !authorizingInBrowser, let originalClient = client else { return }
        if serverMode == .localManaged {
            guard case .running(let port) = backend.state, originalClient.origin == "http://localhost:\(port)" else { return }
        }
        let generation = sessionGeneration
        authorizationID = UUID()
        let authorizationID = self.authorizationID
        authorizingInBrowser = true
        errorMessage = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.authorizationID == authorizationID {
                    self.authorizationTask = nil
                    self.authorizingInBrowser = false
                }
            }
            do {
                guard let candidate = try await APIClient.browserLogin(origin: originalClient.origin, openBrowser: openBrowser) else {
                    guard !Task.isCancelled, self.isCurrent(originalClient, generation: generation),
                          self.me == nil, self.authorizationID == authorizationID else { return }
                    self.errorMessage = "Browser sign-in was denied. You can try again."
                    return
                }
                guard !Task.isCancelled else {
                    await self.revokeProvisionalBrowserLogin(candidate)
                    return
                }
                guard self.adoptBrowserLoginCandidate(candidate, replacing: originalClient, generation: generation) else {
                    await self.revokeProvisionalBrowserLogin(candidate)
                    return
                }
                await self.refresh(ifCurrent: candidate, generation: self.sessionGeneration)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, self.isCurrent(originalClient, generation: generation) else { return }
                guard self.authorizationID == authorizationID else { return }
                self.errorMessage = error.localizedDescription
            }
        }
        authorizationTask = task
        await task.value
    }

    func adoptBrowserLoginCandidate(_ candidate: APIClient, replacing originalClient: APIClient, generation: UInt64) -> Bool {
        guard isCurrent(originalClient, generation: generation), me == nil else { return false }
        client = candidate
        sessionGeneration &+= 1
        return true
    }

    private func revokeProvisionalBrowserLogin(_ client: APIClient) async {
        await Task.detached(priority: .utility) {
            do {
                try await client.logout()
            } catch APIError.unauthorized {
            } catch {
                NSLog("Harness browser sign-in cleanup failed; the provisional session may still be active.")
            }
        }.value
    }

    func verifyMonitorAction(
        client: APIClient, canActNow: () -> Bool,
        openBrowser: @escaping @Sendable (URL) throws -> Void
    ) async {
        guard self.client === client, canActNow(), !authorizingInBrowser else { return }
        await stepUpInBrowser(openBrowser: openBrowser)
    }

    @discardableResult
    func stepUpInBrowser(openBrowser: @escaping @Sendable (URL) throws -> Void) async -> Bool {
        guard !backend.terminationRequested, !authorizingInBrowser, let client, let currentMe = me else { return false }
        let generation = sessionGeneration
        let sessionID = currentMe.session.id
        let userID = currentMe.user.id
        var verified = false
        authorizationID = UUID()
        let authorizationID = self.authorizationID
        authorizingInBrowser = true
        errorMessage = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.authorizationID == authorizationID {
                    self.authorizationTask = nil
                    self.authorizingInBrowser = false
                }
            }
            do {
                guard try await client.browserStepUp(openBrowser: openBrowser) else {
                    guard self.isCurrent(client, generation: generation), self.me?.user.id == userID,
                          self.me?.session.id == sessionID, self.authorizationID == authorizationID else { return }
                    self.errorMessage = "Browser verification was denied. You can try again."
                    return
                }
                try Task.checkCancellation()
                guard self.isCurrent(client, generation: generation) else { return }
                let refreshedMe = try await client.me()
                try Task.checkCancellation()
                guard self.isCurrent(client, generation: generation), self.authorizationID == authorizationID else { return }
                guard refreshedMe.user.id == userID, refreshedMe.session.id == sessionID else {
                    self.errorMessage = "Browser verification did not confirm the current account and session. You can try again."
                    return
                }
                guard refreshedMe.session.stepUpFresh, let stepUpAt = refreshedMe.session.stepUpAt, stepUpAt > 0 else {
                    self.errorMessage = "Browser verification did not make this session fresh. You can try again."
                    return
                }
                if self.me != refreshedMe { self.sessionGeneration &+= 1 }
                self.me = refreshedMe
                verified = true
            } catch APIError.unauthorized {
                guard !Task.isCancelled, self.isCurrent(client, generation: generation) else { return }
                await self.refresh(ifCurrent: client, generation: generation)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, self.isCurrent(client, generation: generation) else { return }
                guard self.authorizationID == authorizationID else { return }
                self.errorMessage = error.localizedDescription
            }
        }
        authorizationTask = task
        await task.value
        return verified && self.client === client && me?.user.id == userID && me?.session.id == sessionID
    }

    func cancelBrowserAuthorization() {
        authorizationID = UUID()
        authorizationTask?.cancel()
        authorizationTask = nil
        authorizingInBrowser = false
    }

    func createOrg(name: String, slug: String, client: APIClient, generation: UInt64) async throws -> Org {
        guard isCurrent(client, generation: generation) else { throw CancellationError() }
        guard let sessionID = me?.session.id else { throw CancellationError() }
        let org: Org
        do {
            org = try await client.createOrg(name: name, slug: slug)
        } catch {
            guard isCurrent(client, generation: generation) else { throw CancellationError() }
            throw error
        }
        guard isCurrent(client, generation: generation) else { throw CancellationError() }
        await refresh(ifCurrent: client, generation: generation)
        guard self.client === client,
              me?.session.id == sessionID else { throw CancellationError() }
        guard me?.orgs.contains(where: { $0.id == org.id }) == true else {
            let detail = errorMessage ?? "The created organisation is missing from the refreshed account."
            throw APIError.transport("Organisation was created, but the account refresh failed: \(detail)")
        }
        return org
    }

    private func clearSession() {
        me = nil
        sessions = []
    }
}
