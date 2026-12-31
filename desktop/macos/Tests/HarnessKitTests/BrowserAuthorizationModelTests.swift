import HarnessKit
import XCTest
@testable import HarnessMac

@MainActor
final class BrowserAuthorizationModelTests: XCTestCase {
    func testMissingBrowserAuthorizationRouteStaysRetryable() async throws {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let candidates = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        let bun = try XCTUnwrap(candidates.map { URL(fileURLWithPath: $0).appendingPathComponent("bun") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) })
        let script = #"""
        const server = Bun.serve({ hostname: "127.0.0.1", port: Number(process.env.HARNESS_PORT), fetch(request) {
          if (new URL(request.url).pathname === "/api/health") return Response.json({ ok: true, instanceId: "fixture", version: "test" });
          return Response.json({ error: "not_found" }, { status: 404 });
        }});
        console.log(`listening on http://127.0.0.1:${server.port}`);
        """#
        let launch = BackendLaunch(executable: bun, arguments: ["-e", script], directory: nil)
        let backendHome = FileManager.default.temporaryDirectory.appendingPathComponent("harness-browser-auth-\(UUID().uuidString)")
        let backend = BackendProcess(home: backendHome, launch: launch)
        await backend.start()
        defer { _ = backend.stop() }

        guard case .running(let port) = backend.state else {
            XCTFail("Browser authorization fixture did not start: \(backend.log.joined(separator: "\n"))")
            return
        }
        let originalClient = APIClient(port: port)
        let model = AppModel(backend: backend, client: originalClient)
        await model.signInInBrowser(openBrowser: { _ in XCTFail("A 404 must not open the browser") })

        XCTAssertEqual(model.errorMessage, "Server error 404: desktop authorization request failed")
        XCTAssertFalse(model.authorizingInBrowser)
        XCTAssertTrue(model.client === originalClient)
        XCTAssertNil(model.me)
    }

    func testBrowserLoginDenialIsVisibleAndRetryable() async throws {
        let (backend, origin) = try await startBrowserDenialServer()
        defer { _ = backend.stop() }

        let originalClient = APIClient(origin: origin)
        let model = AppModel(backend: backend, client: originalClient)
        await model.signInInBrowser(openBrowser: { _ in })

        XCTAssertEqual(model.errorMessage, "Browser sign-in was denied. You can try again.")
        XCTAssertFalse(model.authorizingInBrowser)
        XCTAssertTrue(model.client === originalClient)
        XCTAssertNil(model.me)
    }

    func testConnectingToManagedInstanceKeepsItRunning() async throws {
        let (backend, origin) = try await startBrowserDenialServer()
        defer { _ = backend.stop() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let originalClient = APIClient(origin: origin)
        let model = AppModel(backend: backend, client: originalClient, defaults: defaults)
        let generation = model.sessionGeneration
        let pid = try XCTUnwrap(backend.pid)
        let state = backend.state
        let (alias, aliasOrigin) = try await startBrowserDenialServer()
        defer { _ = alias.stop() }
        XCTAssertNotEqual(aliasOrigin, origin)
        do {
            try await model.connectRemote(origin: aliasOrigin, defaults: defaults)
            XCTFail("The managed instance cannot become its own remote server")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("managed"))
        }
        XCTAssertEqual(model.serverMode, .localManaged)
        XCTAssertTrue(model.client === originalClient)
        XCTAssertEqual(model.sessionGeneration, generation)
        XCTAssertNil(defaults.string(forKey: "harness.macos.server.mode"))
        XCTAssertNil(defaults.string(forKey: "harness.macos.remote.origin"))
        XCTAssertNil(defaults.object(forKey: "harness.macos.onboarding.completed"))
        XCTAssertEqual(backend.pid, pid)
        XCTAssertEqual(backend.state, state)
        let health = try await originalClient.health()
        XCTAssertEqual(health.instanceId, "fixture")
    }

    func testRemoteBrowserLoginUsesTheSelectedOriginWithoutALocalBackend() async throws {
        let (server, origin) = try await startBrowserDenialServer()
        defer { _ = server.stop() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        try await model.connectRemote(origin: origin, defaults: defaults)
        let remoteClient = try XCTUnwrap(model.client)
        await model.signInInBrowser(openBrowser: { _ in })
        XCTAssertEqual(model.errorMessage, "Browser sign-in was denied. You can try again.")
        XCTAssertFalse(model.authorizingInBrowser)
        model.backendReplaced(port: 41002)
        XCTAssertTrue(model.client === remoteClient)
        let restored = AppModel(defaults: defaults)
        await restored.boot()
        XCTAssertEqual(restored.client?.origin, origin)
    }

    func testLateBrowserLoginCannotReplaceAChangedSession() {
        let current = APIClient(port: 41001)
        let lateCandidate = APIClient(port: 41002)
        let model = AppModel(client: current)

        XCTAssertFalse(model.adoptBrowserLoginCandidate(lateCandidate, replacing: current, generation: 1))
        XCTAssertFalse(model.adoptBrowserLoginCandidate(lateCandidate, replacing: APIClient(port: 41003), generation: 0))
        XCTAssertTrue(model.client === current)
        XCTAssertEqual(model.sessionGeneration, 0)
    }
}

@MainActor
func startBrowserDenialServer() async throws -> (BackendProcess, String) {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    let candidates = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
    let bun = try XCTUnwrap(candidates.map { URL(fileURLWithPath: $0).appendingPathComponent("bun") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) })
    let script = #"""
    const server = Bun.serve({ hostname: "127.0.0.1", port: Number(process.env.HARNESS_PORT), async fetch(request) {
      if (new URL(request.url).pathname === "/api/health") return Response.json({ ok: true, instanceId: "fixture", version: "test" });
      if (new URL(request.url).pathname === "/api/onboarding/status") {
        return Response.json({
          initialized: true, hasUsers: true, instanceId: "fixture", version: "test", platform: "macos",
          origin: server.url.origin, tunnel: {}, cloudflareAccessEnabled: false, oidcProviderCount: 0
        });
      }
      if (new URL(request.url).pathname === "/api/auth/desktop/requests") {
        const body = await request.json();
        const requestId = "A".repeat(43);
        fetch(`${body.callbackUri}?error=access_denied&state=${body.state}`);
        return Response.json({ requestId, authorizationUrl: `http://localhost:${server.port}/#/desktop/authorize/${requestId}`, expiresAt: Date.now() + 60000 }, { status: 201 });
      }
      return Response.json({ error: "not_found" }, { status: 404 });
    }});
    console.log(`listening on http://127.0.0.1:${server.port}`);
    """#
    let launch = BackendLaunch(executable: bun, arguments: ["-e", script], directory: nil)
    let backendHome = FileManager.default.temporaryDirectory.appendingPathComponent("harness-browser-denial-\(UUID().uuidString)")
    let backend = BackendProcess(home: backendHome, launch: launch)
    await backend.start()
    guard case .running(let port) = backend.state else {
        _ = backend.stop()
        throw APIError.transport("Browser denial fixture did not start: \(backend.log)")
    }
    return (backend, "http://localhost:\(port)")
}
