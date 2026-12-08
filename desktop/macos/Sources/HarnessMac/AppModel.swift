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
    private(set) var me: Me?
    private(set) var sessions: [SessionInfo] = []
    private(set) var loading = false
    private(set) var errorMessage: String?
    private(set) var sessionGeneration: UInt64 = 0
    private(set) var onboardingCompleted: Bool
    private(set) var serverMode: ServerConnectionMode
    private(set) var remoteOrigin: String
    private var refreshGeneration: UInt64 = 0

    init(backend: BackendProcess = BackendProcess(), client: APIClient? = nil, defaults: UserDefaults = .standard) {
        self.backend = backend
        self.client = client
        self.onboardingCompleted = client != nil || defaults.bool(forKey: Self.onboardingKey)
        let savedMode = defaults.string(forKey: Self.modeKey).flatMap(ServerConnectionMode.init(rawValue:))
        self.serverMode = savedMode ?? .localManaged
        self.remoteOrigin = defaults.string(forKey: Self.remoteOriginKey) ?? "https://"
    }

    var orgs: [Org] { me?.orgs ?? [] }

    func boot() async {
        guard onboardingCompleted, client == nil else { return }
        if serverMode == .remote, let url = URL(string: remoteOrigin), url.scheme != nil, url.host != nil {
            client = APIClient(origin: remoteOrigin)
            sessionGeneration &+= 1
            return
        }
        let generation = sessionGeneration
        await backend.start()
        guard client == nil, sessionGeneration == generation else { return }
        if case .running(let port) = backend.state {
            client = APIClient(port: port)
            sessionGeneration &+= 1
        }
    }

    func useLocalServer(defaults: UserDefaults = .standard) async {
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
        guard let url = URL(string: trimmed), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else {
            throw APIError.transport("Enter a valid http:// or https:// origin.")
        }
        let probe = APIClient(origin: trimmed)
        _ = try await probe.onboardingStatus()
        _ = backend.stop()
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
        guard backend.stop() else {
            errorMessage = backend.shutdownWarning ?? "The backend did not stop, so it was not restarted."
            return
        }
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
