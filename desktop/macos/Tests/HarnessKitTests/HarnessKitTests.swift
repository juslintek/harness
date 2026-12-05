import Foundation
import HarnessKit
@testable import HarnessMac
import XCTest

private struct MissingBinary: Error, CustomStringConvertible {
    let description: String
}

@MainActor
final class HarnessKitTests: XCTestCase {
    private func binary() throws -> URL {
        let fromEnv = ProcessInfo.processInfo.environment["HARNESS_BIN"].flatMap { $0.isEmpty ? nil : $0 }
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = fromEnv ?? packageRoot.appendingPathComponent("../../zig/zig-out/bin/harness").standardized.path
        guard FileManager.default.isExecutableFile(atPath: path) else {
            let message = "harness binary not found at \(path). Build it with: cd zig && zig build -Doptimize=ReleaseSafe -Dembed-ui=false (or set HARNESS_BIN)"
            XCTFail(message)
            throw MissingBinary(description: message)
        }
        return URL(fileURLWithPath: path)
    }

    private func startBackend() async throws -> (backend: BackendProcess, client: APIClient, binary: URL) {
        let binary = try binary()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-test-\(UUID().uuidString)")
        let backend = BackendProcess(home: home, launch: .zig(binary: binary, developmentConsoleCodes: true))
        addTeardownBlock { @MainActor in
            backend.stop()
            try? FileManager.default.removeItem(at: home)
        }
        await backend.start()
        guard case .running(let port) = backend.state else {
            XCTFail("backend not running: \(backend.state)\n\(backend.log.suffix(15).joined(separator: "\n"))")
            throw MissingBinary(description: "backend did not start")
        }
        return (backend, APIClient(port: port), binary)
    }

    private func enroll(_ email: String, backend: BackendProcess, client: APIClient, binary: URL) throws {
        let child = Process()
        child.executableURL = binary
        child.arguments = ["enroll", "--email", email, "--name", "Test User"]
        child.environment = [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
            "HARNESS_HOME": backend.home.path,
            "HARNESS_ORIGIN": client.origin,
        ]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0, "harness enroll failed")
    }

    private func emailCode(for email: String, in backend: BackendProcess) async throws -> String {
        let marker = "email code for \(email): "
        for _ in 0..<100 {
            if let line = backend.log.last(where: { $0.contains(marker) }),
               let range = line.range(of: marker) {
                return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("no '\(marker)' line in backend log: \(backend.log.suffix(10))")
        throw MissingBinary(description: "no code")
    }

    private func signIn(_ email: String, _ fixture: (backend: BackendProcess, client: APIClient, binary: URL)) async throws {
        try enroll(email, backend: fixture.backend, client: fixture.client, binary: fixture.binary)
        try await fixture.client.requestCode(email: email)
        let code = try await emailCode(for: email, in: fixture.backend)
        let user = try await fixture.client.verify(email: email, code: code)
        XCTAssertEqual(user.email, email)
    }

    private func processIsGone(_ pid: Int32) async throws -> Bool {
        for _ in 0..<100 {
            if kill(pid, 0) == -1, errno == ESRCH { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    func testStartHealthStopLeavesNoChild() async throws {
        let (backend, client, _) = try await startBackend()
        let health = try await client.health()
        XCTAssertTrue(health.ok)
        XCTAssertFalse(health.instanceId.isEmpty)
        XCTAssertEqual(backend.health, health)

        let pid = try XCTUnwrap(backend.pid)
        XCTAssertTrue(backend.stop())
        XCTAssertEqual(backend.state, .stopped)
        let gone = try await processIsGone(pid)
        XCTAssertTrue(gone, "child \(pid) still alive after stop()")
    }

    func testStopWaitsForGracefulBackendShutdown() async throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let serverDir = packageRoot.appendingPathComponent("../../code").standardized
        let bun = try BackendLaunch.bun(serverDir: serverDir, developmentConsoleCodes: false)
        let script = packageRoot.appendingPathComponent("Tests/support/graceful-backend.ts")
        let launch = BackendLaunch(executable: bun.executable, arguments: [script.path], directory: serverDir)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-stop-test-\(UUID().uuidString)")
        let backend = BackendProcess(home: home, launch: launch)
        addTeardownBlock { @MainActor in
            _ = backend.stop()
            try? FileManager.default.removeItem(at: home)
        }
        await backend.start()
        guard case .running = backend.state else { throw MissingBinary(description: "delayed backend did not start") }
        let pid = try XCTUnwrap(backend.pid)
        let started = Date()
        XCTAssertTrue(backend.stop())
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 5)
        let gone = try await processIsGone(pid)
        XCTAssertTrue(gone)
    }

    func testEmailSignInFlow() async throws {
        let fixture = try await startBackend()
        let client = fixture.client
        let email = "flow@example.com"
        try await signIn(email, fixture)

        let me = try await client.me()
        XCTAssertEqual(me.user.email, email)
        XCTAssertEqual(me.session.method, "email")

        let sessions = try await client.sessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.current, true)

        try await client.logout()
        do {
            _ = try await client.me()
            XCTFail("me() succeeded after logout")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
    }

    func testWrongCodeAndForbiddenRoute() async throws {
        let fixture = try await startBackend()
        let client = fixture.client
        let email = "errors@example.com"
        try enroll(email, backend: fixture.backend, client: client, binary: fixture.binary)
        try await client.requestCode(email: email)

        do {
            _ = try await client.verify(email: email, code: "000000")
            XCTFail("wrong code was accepted")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
        let health = try await client.health()
        XCTAssertTrue(health.ok, "backend should survive a rejected code")

        let code = try await emailCode(for: email, in: fixture.backend)
        _ = try await client.verify(email: email, code: code)
        do {
            _ = try await client.get("/api/runs")
            XCTFail("non-admin could list runs")
        } catch {
            XCTAssertEqual(error as? APIError, .forbidden)
        }
    }

    func testKilledChildIsReportedAsUnexpectedExit() async throws {
        let (backend, _, _) = try await startBackend()
        let pid = try XCTUnwrap(backend.pid)
        kill(pid, SIGKILL)
        for _ in 0..<100 {
            if case .exited = backend.state { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .exited(let reason) = backend.state else {
            return XCTFail("state after SIGKILL: \(backend.state)")
        }
        XCTAssertTrue(reason.contains("signal 9"), reason)
        XCTAssertNil(backend.pid)
    }
}

private actor Events {
    private(set) var items: [String?] = []
    private(set) var disconnects = 0
    func add(_ item: String?) { items.append(item) }
    func disconnected() { disconnects += 1 }
}

@MainActor
final class MonitorLoadGateTests: XCTestCase {
    func testNewestMonitorResponseWinsAndSessionChangesRejectOldResponse() {
        let gate = MonitorLoadGate()
        let first = gate.begin(sessionGeneration: 4)
        let second = gate.begin(sessionGeneration: 4)

        XCTAssertFalse(gate.accepts(first, currentSessionGeneration: 4))
        XCTAssertTrue(gate.accepts(second, currentSessionGeneration: 4))

        let beforeLogout = gate.begin(sessionGeneration: 4)
        XCTAssertFalse(gate.accepts(beforeLogout, currentSessionGeneration: 5))
    }

    func testInvalidatingAfterSuccessfulMutationRejectsEarlierListResponse() {
        let gate = MonitorLoadGate()
        let pendingSnapshot = gate.begin(sessionGeneration: 2)

        gate.invalidate()
        let decidedSnapshot = gate.begin(sessionGeneration: 2)

        XCTAssertFalse(gate.accepts(pendingSnapshot, currentSessionGeneration: 2))
        XCTAssertTrue(gate.accepts(decidedSnapshot, currentSessionGeneration: 2))
    }

    func testCurrentSessionDenialInvalidatesNewerPendingRequestUntilFreshAuthorization() {
        let gate = MonitorLoadGate()
        let denied = gate.begin(sessionGeneration: 7)
        let newerPending = gate.begin(sessionGeneration: 7)

        XCTAssertTrue(gate.deny(denied, currentSessionGeneration: 7))
        XCTAssertFalse(gate.authorize(newerPending, currentSessionGeneration: 7))

        let fresh = gate.begin(sessionGeneration: 7)
        XCTAssertTrue(gate.authorize(fresh, currentSessionGeneration: 7))
        XCTAssertFalse(gate.deny(denied, currentSessionGeneration: 7))
    }

    func testNewerConfirmedAuthorizationSupersedesLateDenial() {
        let gate = MonitorLoadGate()
        let denied = gate.begin(sessionGeneration: 8)
        let authorized = gate.begin(sessionGeneration: 8)

        XCTAssertTrue(gate.authorize(authorized, currentSessionGeneration: 8))
        XCTAssertFalse(gate.deny(denied, currentSessionGeneration: 8))
    }

    func testRunsDenialFromOldSessionCannotInvalidateCurrentSelectionOrResponse() {
        let gate = MonitorLoadGate()
        let oldRequest = gate.begin(sessionGeneration: 8)
        let currentRequest = gate.begin(sessionGeneration: 9)
        let selection = MonitorSelectionState(pane: .runs, runSelection: "new-run")
        let runs = ["new-run"]

        XCTAssertFalse(gate.deny(oldRequest, currentSessionGeneration: 9))
        XCTAssertTrue(gate.authorize(currentRequest, currentSessionGeneration: 9))
        XCTAssertEqual(selection.pane, .runs)
        XCTAssertEqual(selection.runSelection, "new-run")
        XCTAssertEqual(runs, ["new-run"])
    }

    func testAcceptedStopsStayRunAndSessionScopedUntilEachRunTerminates() throws {
        var latch = RunStopLatch()
        let runA = try JSONDecoder().decode(Run.self, from: Data("""
        {"id":"r","memberId":null,"agentId":"fake","model":null,"repo":"/r","branch":null,"prompt":"wait","state":"running","reason":null,"createdAt":1,"startedAt":2,"endedAt":null,"inputTokens":0,"outputTokens":0}
        """.utf8))
        let terminalA = try JSONDecoder().decode(Run.self, from: Data("""
        {"id":"r","memberId":null,"agentId":"fake","model":null,"repo":"/r","branch":null,"prompt":"wait","state":"killed","reason":null,"createdAt":1,"startedAt":2,"endedAt":3,"inputTokens":0,"outputTokens":0}
        """.utf8))
        let runB = try JSONDecoder().decode(Run.self, from: Data("""
        {"id":"b","memberId":null,"agentId":"fake","model":null,"repo":"/r","branch":null,"prompt":"wait","state":"running","reason":null,"createdAt":1,"startedAt":2,"endedAt":null,"inputTokens":0,"outputTokens":0}
        """.utf8))
        let sameSessionAfterRefresh = "client:session-1"

        latch.acknowledge(runID: runA.id, sessionIdentity: sameSessionAfterRefresh)
        latch.acknowledge(runID: runB.id, sessionIdentity: sameSessionAfterRefresh)
        XCTAssertTrue(latch.isUnavailable(runA, sessionIdentity: sameSessionAfterRefresh))
        XCTAssertTrue(latch.isUnavailable(runB, sessionIdentity: sameSessionAfterRefresh))
        XCTAssertTrue(latch.isLatched(runID: runA.id, sessionIdentity: sameSessionAfterRefresh))
        XCTAssertFalse(MonitorActionPolicy.canStop(runA, snapshotCurrent: !latch.isLatched(runID: runA.id, sessionIdentity: sameSessionAfterRefresh), authorized: true, busy: false))

        XCTAssertTrue(latch.isUnavailable(terminalA, sessionIdentity: sameSessionAfterRefresh))
        XCTAssertFalse(latch.isLatched(runID: runA.id, sessionIdentity: sameSessionAfterRefresh))
        XCTAssertTrue(latch.isLatched(runID: runB.id, sessionIdentity: sameSessionAfterRefresh))
        XCTAssertFalse(MonitorActionPolicy.canStop(terminalA, snapshotCurrent: true, authorized: true, busy: false))

        XCTAssertTrue(latch.isUnavailable(runB, sessionIdentity: sameSessionAfterRefresh))
        XCTAssertFalse(latch.isUnavailable(runB, sessionIdentity: "client:other-session"))
    }

    func testMonitorSelectionResetPreservesOtherPanesAndClearsAffectedMonitor() {
        for pane in [Pane.account, .chat, .board("p")] {
            var selection = MonitorSelectionState(pane: pane, runSelection: "r")
            selection.clearMonitorSelection()
            XCTAssertEqual(selection.pane, pane)
            XCTAssertNil(selection.runSelection)
        }

        var runs = MonitorSelectionState(pane: .runs, runSelection: "r")
        runs.clearMonitorSelection(.runs)
        XCTAssertNil(runs.pane)
        XCTAssertNil(runs.runSelection)

        var approvals = MonitorSelectionState(pane: .approvals, runSelection: nil)
        approvals.clearMonitorSelection(.approvals)
        XCTAssertNil(approvals.pane)
    }

    func testDecisionConflictsInvalidateApprovalActionsUntilConfirmedReload() throws {
        let expiry = Int(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        let pending = try JSONDecoder().decode(Approval.self, from: Data("""
        {"id":"a","runId":"r","command":"git push","reason":null,"status":"pending","decidedBy":null,"createdAt":0,"expiresAt":\(expiry),"decidedAt":null}
        """.utf8))
        var snapshot = ApprovalActionSnapshot()

        for status in [404, 409] {
            snapshot.confirm([pending])
            XCTAssertNotNil(snapshot.resolve(pending.id))
            XCTAssertTrue(snapshot.invalidateAfterConflict(status: status))
            XCTAssertFalse(snapshot.isCurrent)
            XCTAssertNil(snapshot.resolve(pending.id), "stale row stayed actionable after HTTP \(status)")
            XCTAssertFalse(snapshot.invalidateAfterConflict(status: 503))
            XCTAssertNil(snapshot.resolve(pending.id), "failed or superseded reload restored the old row")
        }

        snapshot.confirm([pending])
        XCTAssertNotNil(snapshot.resolve(pending.id), "a confirmed reload should make its current row available")
    }

    func testFailedApprovalReloadInvalidatesQueuedDecisionButKeepsDisplayedRows() async throws {
        let expiry = Int(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        let pending = try JSONDecoder().decode(Approval.self, from: Data("""
        {"id":"a","runId":"r","command":"git push","reason":null,"status":"pending","decidedBy":null,"createdAt":0,"expiresAt":\(expiry),"decidedAt":null}
        """.utf8))
        var snapshot = ApprovalActionSnapshot()
        let displayedRows = [pending]
        snapshot.confirm(displayedRows)
        let actionsEnabled = snapshot.isCurrent
        var posts = 0
        let queuedDecision = Task {
            guard actionsEnabled,
                  let current = snapshot.resolve(pending.id), current.isWaiting() else { return }
            posts += 1
        }

        snapshot.invalidate()
        await queuedDecision.value

        XCTAssertEqual(posts, 0)
        XCTAssertEqual(displayedRows, [pending])
        XCTAssertNil(snapshot.resolve(pending.id))
    }

    func testApprovalActionRequiresCurrentAuthorizedUnexpiredPendingRow() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiry = Int(now.timeIntervalSince1970 * 1000) + 60_000
        let pending = try JSONDecoder().decode(Approval.self, from: Data("""
        {"id":"a","runId":"r","command":"git push","reason":null,"status":"pending","decidedBy":null,"createdAt":0,"expiresAt":\(expiry),"decidedAt":null}
        """.utf8))
        let decided = try JSONDecoder().decode(Approval.self, from: Data("""
        {"id":"a","runId":"r","command":"git push","reason":null,"status":"approved","decidedBy":"user:u","createdAt":0,"expiresAt":\(expiry),"decidedAt":1}
        """.utf8))

        XCTAssertTrue(MonitorActionPolicy.canDecide(pending, snapshotCurrent: true, authorized: true, busy: false, now: now))
        XCTAssertFalse(MonitorActionPolicy.canDecide(pending, snapshotCurrent: false, authorized: true, busy: false, now: now))
        XCTAssertFalse(MonitorActionPolicy.canDecide(pending, snapshotCurrent: true, authorized: false, busy: false, now: now))
        XCTAssertFalse(MonitorActionPolicy.canDecide(pending, snapshotCurrent: true, authorized: true, busy: true, now: now))
        XCTAssertFalse(MonitorActionPolicy.canDecide(decided, snapshotCurrent: true, authorized: true, busy: false, now: now))
        XCTAssertFalse(MonitorActionPolicy.canDecide(pending, snapshotCurrent: true, authorized: true, busy: false,
                                                    now: Date(timeIntervalSince1970: Double(pending.expiresAt) / 1000 + 1)))
    }

    func testRunStopRequiresCurrentAuthorizedLiveRun() throws {
        let running = try JSONDecoder().decode(Run.self, from: Data("""
        {"id":"r","memberId":null,"agentId":"fake","model":null,"repo":"/r","branch":null,"prompt":"wait","state":"running","reason":null,"createdAt":1,"startedAt":2,"endedAt":null,"inputTokens":0,"outputTokens":0}
        """.utf8))
        let finished = try JSONDecoder().decode(Run.self, from: Data("""
        {"id":"r","memberId":null,"agentId":"fake","model":null,"repo":"/r","branch":null,"prompt":"wait","state":"killed","reason":null,"createdAt":1,"startedAt":2,"endedAt":3,"inputTokens":0,"outputTokens":0}
        """.utf8))

        XCTAssertTrue(MonitorActionPolicy.canStop(running, snapshotCurrent: true, authorized: true, busy: false))
        XCTAssertFalse(MonitorActionPolicy.canStop(running, snapshotCurrent: false, authorized: true, busy: false))
        XCTAssertFalse(MonitorActionPolicy.canStop(running, snapshotCurrent: true, authorized: false, busy: false))
        XCTAssertFalse(MonitorActionPolicy.canStop(running, snapshotCurrent: true, authorized: true, busy: true))
        XCTAssertFalse(MonitorActionPolicy.canStop(finished, snapshotCurrent: true, authorized: true, busy: false))
        XCTAssertFalse(MonitorActionPolicy.canStop(nil, snapshotCurrent: true, authorized: true, busy: false))
    }
}

/// Runs against the real TypeScript server. Users and sessions are written into harness.db by
/// Tests/support/seed.ts before the server starts, since the server has no CLI enroll.
@MainActor
final class TSServerTests: XCTestCase {
    private struct Seed: Decodable {
        let userId: String
        let cookie: String
        let repo: String
    }

    private struct SessionRaceState: Decodable {
        let logoutEntered: Bool
        let revokeEntered: Bool
        let orgEntered: Bool
        let orgCreateCount: Int
    }

    private func fail(_ message: String) -> Error {
        XCTFail(message)
        return MissingBinary(description: message)
    }

    private func startServer(developmentConsoleCodes: Bool = true) async throws -> (backend: BackendProcess, client: APIClient, seed: Seed) {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let serverDir = packageRoot.appendingPathComponent("../../code").standardized
        let launch: BackendLaunch
        do {
            launch = try .bun(serverDir: serverDir, developmentConsoleCodes: developmentConsoleCodes)
        } catch {
            // The message says what to provision: bun on PATH, and `bun install` in code/.
            throw fail("TS server not runnable: \(error)")
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-ts-test-\(UUID().uuidString)")
        let script = packageRoot.appendingPathComponent("Tests/support/seed.ts").path
        let seeder = Process()
        seeder.executableURL = launch.executable
        seeder.arguments = [script, home.path]
        seeder.currentDirectoryURL = serverDir
        let out = Pipe()
        seeder.standardOutput = out
        try seeder.run()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        seeder.waitUntilExit()
        guard seeder.terminationStatus == 0, let seed = try? JSONDecoder().decode(Seed.self, from: output) else {
            throw fail("seed.ts failed with status \(seeder.terminationStatus): \(String(decoding: output, as: UTF8.self))")
        }
        // The fake agents come out of seed.ts; the server only honours them with HARNESS_TEST=1.
        guard let raw = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
              let agents = raw["agents"], let agentsData = try? JSONSerialization.data(withJSONObject: agents)
        else { throw fail("seed.ts printed no agents") }
        let testLaunch = BackendLaunch(
            executable: launch.executable, arguments: launch.arguments, directory: launch.directory,
            environment: launch.environment.merging(["HARNESS_TEST": "1", "HARNESS_TEST_AGENTS": String(decoding: agentsData, as: UTF8.self)]) { _, new in new },
            emailCodeDeliveryMode: launch.emailCodeDeliveryMode)
        let backend = BackendProcess(home: home, launch: testLaunch)
        addTeardownBlock { @MainActor in
            backend.stop()
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(atPath: seed.repo)
        }
        await backend.start()
        guard case .running(let port) = backend.state else {
            throw fail("TS server not running: \(backend.state)\n\(backend.log.suffix(15).joined(separator: "\n"))")
        }
        let client = APIClient(port: port)
        client.installSessionCookie(seed.cookie)
        return (backend, client, seed)
    }

    private func startSessionRaceServer(mode: String) async throws -> (backend: BackendProcess, client: APIClient) {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let serverDir = packageRoot.appendingPathComponent("../../code").standardized
        let baseLaunch = try BackendLaunch.bun(serverDir: serverDir, developmentConsoleCodes: true)
        let script = packageRoot.appendingPathComponent("Tests/support/session-race.ts")
        let launch = BackendLaunch(executable: baseLaunch.executable, arguments: [script.path], directory: serverDir,
                                  environment: ["SESSION_RACE_MODE": mode], emailCodeDeliveryMode: .developmentConsole)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-session-race-\(UUID().uuidString)")
        let backend = BackendProcess(home: home, launch: launch)
        addTeardownBlock { @MainActor in
            _ = backend.stop()
            try? FileManager.default.removeItem(at: home)
        }
        await backend.start()
        guard case .running(let port) = backend.state else {
            throw fail("session race server not running: \(backend.state)\n\(backend.log.suffix(15).joined(separator: "\n"))")
        }
        let client = APIClient(port: port)
        client.installSessionCookie("harness_session=old")
        return (backend, client)
    }

    private func sessionRaceState(port: Int) async throws -> SessionRaceState {
        let url = URL(string: "http://127.0.0.1:\(port)/control/state")!
        let (data, _) = try await URLSession.shared.data(from: url)
        return try JSONDecoder().decode(SessionRaceState.self, from: data)
    }

    private func releaseSessionRaceGate(_ name: String, port: Int) async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/control/release-\(name)")!)
        request.httpMethod = "POST"
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    func testServerStartsAndIsHealthy() async throws {
        let (backend, client, _) = try await startServer()
        let health = try await client.health()
        XCTAssertTrue(health.ok)
        XCTAssertEqual(backend.health, health)
        let me = try await client.me()
        XCTAssertTrue(me.orgs.isEmpty)
    }

    func testRepeatedBootPreservesSignedInClient() async throws {
        let (backend, client, _) = try await startServer()
        let model = AppModel(backend: backend, client: client)
        await model.refresh()
        let account = try XCTUnwrap(model.me)
        await model.boot()
        XCTAssertTrue(model.client === client)
        XCTAssertEqual(model.me, account)
        let retainedClient = try XCTUnwrap(model.client)
        let retainedAccount = try await retainedClient.me()
        XCTAssertEqual(retainedAccount, account)
    }

    func testOrganizationCreationSurvivesItsAuthenticatedMeRefresh() async throws {
        let (backend, client, _) = try await startServer()
        let model = AppModel(backend: backend, client: client)
        await model.refresh()
        let sessionID = try XCTUnwrap(model.me?.session.id)
        let generation = model.sessionGeneration

        let created = try await model.createOrg(name: "Created", slug: "created", client: client, generation: generation)

        XCTAssertTrue(model.client === client)
        XCTAssertEqual(model.me?.session.id, sessionID)
        XCTAssertNotEqual(model.sessionGeneration, generation)
        XCTAssertTrue(model.me?.orgs.contains(where: { $0.id == created.id }) == true)
    }

    func testStaleOrganizationCreateIsRejectedBeforePost() async throws {
        let (backend, client) = try await startSessionRaceServer(mode: "failed-logout")
        let model = AppModel(backend: backend, client: client)
        await model.refresh()
        let generation = model.sessionGeneration
        await model.signOut()

        do {
            _ = try await model.createOrg(name: "Old", slug: "old", client: client, generation: generation)
            XCTFail("stale organization create succeeded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let port = try XCTUnwrap(portOf(backend) == 0 ? nil : portOf(backend))
        let state = try await sessionRaceState(port: port)
        XCTAssertEqual(state.orgCreateCount, 0)
    }

    func testCreatedOrganizationRefreshFailureRemainsVisible() async throws {
        let (backend, client) = try await startSessionRaceServer(mode: "org-refresh-failure")
        let model = AppModel(backend: backend, client: client)
        await model.refresh()
        let sessionID = try XCTUnwrap(model.me?.session.id)
        let generation = model.sessionGeneration
        let port = try XCTUnwrap(portOf(backend) == 0 ? nil : portOf(backend))

        do {
            _ = try await model.createOrg(name: "Created", slug: "created", client: client, generation: generation)
            XCTFail("refresh failure after create was hidden")
        } catch {
            XCTAssertFalse(error is CancellationError)
            XCTAssertTrue(error.localizedDescription.contains("created"))
            XCTAssertTrue(error.localizedDescription.contains("refresh"))
        }
        XCTAssertTrue(model.client === client)
        XCTAssertEqual(model.me?.session.id, sessionID)
        let state = try await sessionRaceState(port: port)
        XCTAssertEqual(state.orgCreateCount, 1)
    }

    func testStaleOrganizationConflictIsCancelledAfterSessionChanges() async throws {
        let (backend, client) = try await startSessionRaceServer(mode: "held-org-conflict")
        let model = AppModel(backend: backend, client: client)
        await model.refresh()
        let generation = model.sessionGeneration
        let port = try XCTUnwrap(portOf(backend) == 0 ? nil : portOf(backend))
        let create = Task { try await model.createOrg(name: "Old", slug: "old", client: client, generation: generation) }
        try await waitFor("held organization create") { try await self.sessionRaceState(port: port).orgEntered }

        await model.signOut()
        try await releaseSessionRaceGate("org", port: port)

        do {
            _ = try await create.value
            XCTFail("stale organization create succeeded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testCurrentOrganizationConflictRemainsVisibleToSheet() async throws {
        let (backend, client) = try await startSessionRaceServer(mode: "org-conflict")
        let model = AppModel(backend: backend, client: client)
        await model.refresh()

        do {
            _ = try await model.createOrg(name: "Duplicate", slug: "duplicate", client: client,
                                          generation: model.sessionGeneration)
            XCTFail("current organization conflict was hidden")
        } catch {
            XCTAssertEqual(error as? APIError, .server(status: 409, code: "conflict"))
        }
    }

    func testAppModelSignOutReplacesTheEphemeralClientAndAllowsAFreshSession() async throws {
        let (backend, oldClient, _) = try await startServer()
        let email = try await oldClient.me().user.email
        let model = AppModel(backend: backend, client: oldClient)
        await model.refresh()
        XCTAssertEqual(model.me?.user.email, email)
        let oldGeneration = model.sessionGeneration

        let signOut = Task { await model.signOut() }
        for _ in 0..<100 where model.client === oldClient {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isCurrent(oldClient, generation: oldGeneration))
        let newClient = try XCTUnwrap(model.client)
        XCTAssertFalse(newClient === oldClient)
        await signOut.value

        do {
            _ = try await newClient.me()
            XCTFail("new ephemeral client inherited the signed-out cookie")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }

        try await newClient.requestCode(email: email)
        let marker = "email code for \(email): "
        try await waitFor("fresh sign-in code") { backend.log.contains { $0.contains(marker) } }
        let line = try XCTUnwrap(backend.log.last { $0.contains(marker) })
        let code = String(line[try XCTUnwrap(line.range(of: marker)).upperBound...]).trimmingCharacters(in: .whitespaces)
        _ = try await newClient.verify(email: email, code: code)
        await model.refresh(ifCurrent: newClient, generation: model.sessionGeneration)
        XCTAssertEqual(model.me?.user.email, email)
    }

    func testLateRevokeAfterFailedSignOutCannotRefreshTheOldSession() async throws {
        let (backend, oldClient) = try await startSessionRaceServer(mode: "failed-logout")
        let model = AppModel(backend: backend, client: oldClient)
        await model.refresh()
        XCTAssertNotNil(model.me)
        let rows = try await oldClient.sessions()
        let session = try XCTUnwrap(rows.first)
        let port = try XCTUnwrap(portOf(backend) == 0 ? nil : portOf(backend))

        let revoke = Task { await model.revoke(session) }
        try await waitFor("held revoke request") { try await self.sessionRaceState(port: port).revokeEntered }
        await model.signOut()
        XCTAssertNil(model.me)
        XCTAssertFalse(model.client === oldClient)

        try await releaseSessionRaceGate("revoke", port: port)
        await revoke.value
        XCTAssertNil(model.me, "late account response restored a workspace after local sign-out")
    }

    func testDelayedLogoutCookieCannotClearTheNextSignIn() async throws {
        let (backend, oldClient) = try await startSessionRaceServer(mode: "held-logout")
        let model = AppModel(backend: backend, client: oldClient)
        await model.refresh()
        XCTAssertNotNil(model.me)
        let port = try XCTUnwrap(portOf(backend) == 0 ? nil : portOf(backend))

        let signOut = Task { await model.signOut() }
        try await waitFor("held logout response") { try await self.sessionRaceState(port: port).logoutEntered }
        let freshClient = try XCTUnwrap(model.client)
        XCTAssertFalse(freshClient === oldClient)
        try await freshClient.requestCode(email: "fresh@example.com")
        _ = try await freshClient.verify(email: "fresh@example.com", code: "123456")
        await model.refresh(ifCurrent: freshClient, generation: model.sessionGeneration)
        XCTAssertEqual(model.me?.user.email, "session-race@example.com")

        try await releaseSessionRaceGate("logout", port: port)
        await signOut.value
        let freshMe = try await freshClient.me()
        XCTAssertEqual(freshMe.user.email, "session-race@example.com")
        XCTAssertEqual(model.me?.user.email, "session-race@example.com")
    }

    func testSignInCodeReachesTheBackendLog() async throws {
        let (backend, client, _) = try await startServer()
        let email = try await client.me().user.email
        let stranger = APIClient(port: portOf(backend))
        try await stranger.requestCode(email: email)
        let marker = "email code for \(email): "
        for _ in 0..<100 {
            if backend.log.contains(where: { $0.contains(marker) }) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("no '\(marker)' line in backend log: \(backend.log.suffix(10))")
    }

    func testUnavailableEmailDeliveryIsReportedWithoutExposingTheCode() async throws {
        let (backend, client, _) = try await startServer(developmentConsoleCodes: false)
        let email = try await client.me().user.email
        XCTAssertEqual(backend.emailCodeDeliveryMode, .email)
        try await client.requestCode(email: email)
        try await waitFor("SMTP delivery failure") { backend.emailCodeDeliveryFailureCount > 0 }
        XCTAssertFalse(backend.log.contains { $0.contains("email code for \(email):") })
        XCTAssertNotNil(backend.emailCodeDeliveryFailureMessage)
    }

    private func portOf(_ backend: BackendProcess) -> Int {
        if case .running(let port) = backend.state { return port }
        return 0
    }

    private func waitFor(_ what: String, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw fail("timed out waiting for \(what)")
    }

    func testFakeRunFinishesWithEventsAndFramesArrive() async throws {
        let (_, client, seed) = try await startServer()
        let events = Events()
        let watcher = Task { await client.watch(topic: "runs") { await events.add($0) } }
        defer { watcher.cancel() }
        try await waitFor("the runs socket") { await events.items.count >= 1 }

        let id = try await client.startRun(agentId: "fake", repo: seed.repo, prompt: "say hello", model: "fake-model")
        try await waitFor("the run to complete") { try await client.runs().first { $0.id == id }?.state == "completed" }
        let frames = await events.items.compactMap { $0 }
        XCTAssertFalse(frames.isEmpty, "no frame on the runs topic")

        let listed = try await client.runs()
        let run = try XCTUnwrap(listed.first { $0.id == id })
        XCTAssertEqual(run.agentId, "fake")
        XCTAssertEqual(run.model, "fake-model")
        XCTAssertEqual(run.prompt, "say hello")
        XCTAssertFalse(run.isLive)

        let detail = try await client.run(id: id)
        XCTAssertEqual(detail.run, run)
        let said = detail.events.filter { $0.kind == "message" }.compactMap(\.body).joined()
        XCTAssertTrue(said.contains("hello from the fake agent"), said)
        let last = try XCTUnwrap(detail.events.last?.rowid)
        let rest = try await client.run(id: id, after: last)
        XCTAssertTrue(rest.events.isEmpty, "after=<last rowid> should return nothing new")
        do {
            _ = try await client.startRun(agentId: "fake", repo: seed.repo, prompt: "bad account", accountId: "")
            XCTFail("an empty account id was omitted from the request")
        } catch {
            XCTAssertEqual(error as? APIError, .server(status: 400, code: "invalid body"))
        }
    }

    func testCancellingWatchClosesTheSocket() async throws {
        let (backend, client, _) = try await startServer()
        let events = Events()
        let watcher = Task { await client.watch(topic: "runs") { await events.add($0) } }
        try await waitFor("the runs socket") { await events.items.count >= 1 }
        watcher.cancel()
        let returned = expectation(description: "cancelled watcher returns")
        Task {
            await watcher.value
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 5)
        backend.stop()
    }

    func testKillRunningFakeRun() async throws {
        let (_, client, seed) = try await startServer()
        let id = try await client.startRun(agentId: "hang", repo: seed.repo, prompt: "wait")
        try await waitFor("the run to be running") { try await client.run(id: id).run.state == "running" }
        let live = try await client.run(id: id).run.isLive
        XCTAssertTrue(live)

        try await client.killRun(id: id)
        try await waitFor("the run to end") { try await client.run(id: id).run.state == "killed" }
        do {
            try await client.killRun(id: id)
            XCTFail("killing an ended run succeeded")
        } catch {
            XCTAssertEqual(error as? APIError, .server(status: 404, code: "no live run"))
        }
    }

    /// An email-code session is an instance admin here (the seeded user) but never has a passkey check.
    private func emailSession(_ backend: BackendProcess, email: String) async throws -> APIClient {
        guard case .running(let port) = backend.state else { throw fail("not running") }
        let client = APIClient(port: port)
        try await client.requestCode(email: email)
        let marker = "email code for \(email): "
        try await waitFor("the sign-in code") { backend.log.contains { $0.contains(marker) } }
        let line = try XCTUnwrap(backend.log.last { $0.contains(marker) })
        let code = String(line[try XCTUnwrap(line.range(of: marker)).upperBound...]).trimmingCharacters(in: .whitespaces)
        _ = try await client.verify(email: email, code: code)
        return client
    }

    func testStepUpRoutesAreRefusedForAnEmailSession() async throws {
        let (backend, seeded, seed) = try await startServer()
        let email = try await seeded.me().user.email
        let client = try await emailSession(backend, email: email)
        let me = try await client.me()
        XCTAssertEqual(me.session.method, "email")
        XCTAssertFalse(me.session.stepUpFresh)
        _ = try await client.runs()

        for attempt in [
            { _ = try await client.startRun(agentId: "fake", repo: seed.repo, prompt: "x") },
            { try await client.killRun(id: "whatever") },
            { _ = try await client.decideApproval(id: "ap-seeded", approve: true) },
        ] {
            do {
                try await attempt()
                XCTFail("a step-up route succeeded without a passkey check")
            } catch {
                XCTAssertEqual(error as? APIError, .stepUpRequired)
            }
        }
        let still = try await seeded.approvals(status: "pending")
        XCTAssertEqual(still.map(\.id), ["ap-seeded"], "a refused decision must not change the row")
    }

    func testApprovalsListAndDecide() async throws {
        let (_, client, seed) = try await startServer()
        let pending = try await client.approvals(status: "pending")
        XCTAssertEqual(pending.count, 1)
        let approval = try XCTUnwrap(pending.first)
        XCTAssertEqual(approval.id, "ap-seeded")
        XCTAssertEqual(approval.runId, "run-seeded")
        XCTAssertEqual(approval.command, "npm test")
        XCTAssertEqual(approval.reason, "needs ok")
        XCTAssertEqual(approval.status, "pending")
        XCTAssertNil(approval.decidedBy)
        XCTAssertTrue(approval.isWaiting())
        let one = try await client.approvals()
        XCTAssertEqual(one, pending)

        let decided = try await client.decideApproval(id: approval.id, approve: true)
        XCTAssertEqual(decided.status, "approved")
        XCTAssertEqual(decided.decidedBy, "user:\(seed.userId)")
        let after = try await client.approvals(status: "pending")
        XCTAssertTrue(after.isEmpty)
        do {
            _ = try await client.decideApproval(id: approval.id, approve: false)
            XCTFail("a second decision succeeded")
        } catch {
            XCTAssertEqual(error as? APIError, .server(status: 409, code: "not pending"))
        }
    }

    func testUnauthenticatedRunsAndApprovalsAreRejected() async throws {
        let (backend, _, _) = try await startServer()
        guard case .running(let port) = backend.state else { return XCTFail("not running") }
        let stranger = APIClient(port: port)
        do { _ = try await stranger.runs(); XCTFail("runs listed") } catch { XCTAssertEqual(error as? APIError, .unauthorized) }
        do { _ = try await stranger.approvals(); XCTFail("approvals listed") } catch { XCTAssertEqual(error as? APIError, .unauthorized) }
    }

    func testOrgProjectTasksAndMove() async throws {
        let (_, client, seed) = try await startServer()
        let me = try await client.me()
        XCTAssertEqual(me.user.id, seed.userId)

        let org = try await client.createOrg(name: "Acme", slug: "acme")
        let listed = try await client.orgs()
        XCTAssertEqual(listed.map(\.slug), ["acme"])
        let project = try await client.createProject(orgSlug: org.slug, key: "WEB", name: "Web")
        let projects = try await client.projects(orgSlug: org.slug)
        XCTAssertEqual(projects, [project])

        let first = try await client.createTask(projectId: project.id, title: "First", description: "details")
        let second = try await client.createTask(projectId: project.id, title: "Second", status: .todo)
        let tasks = try await client.tasks(projectId: project.id)
        XCTAssertEqual(Set(tasks.map(\.id)), [first.id, second.id])
        XCTAssertEqual(first.status, .backlog)

        let moved = try await client.moveTask(id: first.id, to: .inProgress)
        XCTAssertEqual(moved.status, .inProgress)
        let after = try await client.tasks(projectId: project.id)
        XCTAssertEqual(after.first { $0.id == first.id }?.status, .inProgress)
        XCTAssertEqual(after.first { $0.id == second.id }?.status, .todo)

        _ = try await client.addComment(taskId: first.id, body: "hello")
        let detail = try await client.task(id: first.id)
        XCTAssertEqual(detail.task.status, .inProgress)
        XCTAssertEqual(detail.comments.map(\.body), ["hello"])
        let refreshed = try await client.me()
        XCTAssertEqual(refreshed.orgs.map(\.slug), ["acme"])
    }

    func testWebSocketFrameAfterTaskCreate() async throws {
        let (_, client, _) = try await startServer()
        let org = try await client.createOrg(name: "Live", slug: "live")
        let project = try await client.createProject(orgSlug: org.slug, key: "LV", name: "Live")

        let events = Events()
        let watcher = Task { await client.watch(topic: "org:\(org.id)") { await events.add($0) } }
        defer { watcher.cancel() }
        func waitFor(_ count: Int) async throws -> Bool {
            for _ in 0..<100 {
                if await events.items.count >= count { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }
        let opened = try await waitFor(1)
        XCTAssertTrue(opened, "WebSocket did not open within 5 s")
        let settled = await events.items.count

        _ = try await client.createTask(projectId: project.id, title: "Ping")
        let framed = try await waitFor(settled + 1)
        XCTAssertTrue(framed, "no frame within 5 s after creating a task")
        let frames = await events.items.compactMap { $0 }
        XCTAssertFalse(frames.isEmpty, "only the open event arrived, no frame")
    }

    func testRevokedSessionClosesMonitorSocketAndSignalsDisconnect() async throws {
        let (_, client, seed) = try await startServer()
        let revoker = APIClient(port: try XCTUnwrap(URL(string: client.origin)?.port))
        revoker.installSessionCookie(seed.cookie)
        let events = Events()
        let watcher = Task {
            await client.watch(topic: "approvals", onEvent: { await events.add($0) }, onDisconnect: { await events.disconnected() })
        }
        defer { watcher.cancel() }

        for _ in 0..<100 where await events.items.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let openedCount = await events.items.count
        XCTAssertEqual(openedCount, 1, "monitor socket did not open")

        try await revoker.logout()

        for _ in 0..<100 where await events.disconnects == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let disconnectCount = await events.disconnects
        XCTAssertGreaterThan(disconnectCount, 0, "revoked session did not signal the monitor watcher")
        do {
            _ = try await client.approvals()
            XCTFail("revoked monitor session still listed approvals")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
    }

    func testPathValuesStayInsideTheirSegment() async throws {
        let (_, client, seed) = try await startServer()
        do {
            try await client.revokeSession(id: "a/../../auth/me?x=1#y")
            XCTFail("revoking a bogus session id succeeded")
        } catch {
            guard case .server(let status, _) = error as? APIError else { return XCTFail("unexpected error \(error)") }
            XCTAssertEqual(status, 404)
        }
        let me = try await client.me()
        XCTAssertEqual(me.user.id, seed.userId)
    }

    func testUnauthenticatedClientIsRejected() async throws {
        let (backend, _, _) = try await startServer()
        guard case .running(let port) = backend.state else { return XCTFail("not running") }
        let stranger = APIClient(port: port)
        do {
            _ = try await stranger.tasks(projectId: "does-not-matter")
            XCTFail("unauthenticated tasks list succeeded")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
    }

    func testChatChannelMessagesAndMarkRead() async throws {
        let (_, client, _) = try await startServer()
        let org = try await client.createOrg(name: "Talk", slug: "talk")
        let channel = try await client.createGroup(orgSlug: org.slug, name: "random")
        let listed = try await client.channels(orgSlug: org.slug)
        XCTAssertTrue(listed.contains(channel))

        let first = try await client.postMessage(channelId: channel.id, body: "one")
        let second = try await client.postMessage(channelId: channel.id, body: "two")
        let messages = try await client.messages(channelId: channel.id)
        XCTAssertEqual(messages.map(\.body), ["one", "two"])
        XCTAssertEqual(messages.map(\.id), [first.id, second.id])

        let older = try await client.messages(channelId: channel.id, before: second.cursor)
        XCTAssertEqual(older.map(\.id), [first.id])

        let reply = try await client.postMessage(channelId: channel.id, body: "in thread", threadRootId: first.id)
        let thread = try await client.messages(channelId: channel.id, thread: first.id)
        XCTAssertEqual(thread.map(\.id), [reply.id])
        let topLevel = try await client.messages(channelId: channel.id)
        XCTAssertEqual(topLevel.first { $0.id == first.id }?.replyCount, 1)

        try await client.markRead(channelId: channel.id)
        let after = try await client.channels(orgSlug: org.slug)
        XCTAssertEqual(after.first { $0.id == channel.id }?.unread, 0)
    }

    func testWebSocketFrameAfterMessagePost() async throws {
        let (_, client, _) = try await startServer()
        let org = try await client.createOrg(name: "Live Talk", slug: "live-talk")
        let channel = try await client.createGroup(orgSlug: org.slug, name: "general")

        let events = Events()
        let watcher = Task { await client.watch(topic: "org:\(org.id)") { await events.add($0) } }
        defer { watcher.cancel() }
        func waitFor(_ count: Int) async throws -> Bool {
            for _ in 0..<100 {
                if await events.items.count >= count { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }
        let opened = try await waitFor(1)
        XCTAssertTrue(opened, "WebSocket did not open within 5 s")
        let settled = await events.items.count

        _ = try await client.postMessage(channelId: channel.id, body: "ping")
        let framed = try await waitFor(settled + 1)
        XCTAssertTrue(framed, "no frame within 5 s after posting a message")
        let frames = await events.items.compactMap { $0 }
        XCTAssertFalse(frames.isEmpty, "only the open event arrived, no frame")
    }

    func testUnauthenticatedMessageListIsRejected() async throws {
        let (backend, _, _) = try await startServer()
        guard case .running(let port) = backend.state else { return XCTFail("not running") }
        do {
            _ = try await APIClient(port: port).messages(channelId: "does-not-matter")
            XCTFail("unauthenticated message list succeeded")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
    }
}
