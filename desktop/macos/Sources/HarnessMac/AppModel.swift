import HarnessKit
import Observation

@MainActor @Observable
final class AppModel {
    let backend: BackendProcess
    private(set) var client: APIClient?
    private(set) var me: Me?
    private(set) var sessions: [SessionInfo] = []
    private(set) var loading = false
    private(set) var errorMessage: String?
    private(set) var sessionGeneration: UInt64 = 0
    private var refreshGeneration: UInt64 = 0

    init(backend: BackendProcess = BackendProcess(), client: APIClient? = nil) {
        self.backend = backend
        self.client = client
    }

    var orgs: [Org] { me?.orgs ?? [] }

    func boot() async {
        guard client == nil else { return }
        let generation = sessionGeneration
        await backend.start()
        guard client == nil, sessionGeneration == generation else { return }
        if case .running(let port) = backend.state {
            client = APIClient(port: port)
            sessionGeneration &+= 1
        }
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
        if case .running(let port) = backend.state {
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
