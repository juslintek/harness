import Foundation
import HarnessKit
@testable import HarnessMac
import XCTest

private struct MissingBinary: Error, CustomStringConvertible {
    let description: String
}

private func checkOrganisationSettings(client: APIClient, home: URL) async throws {
    func seed(_ sql: String) throws {
        let sqlite = Process()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = ["-bail", "-cmd", ".timeout 5000", home.appendingPathComponent("harness.db").path, sql]
        try sqlite.run()
        sqlite.waitUntilExit()
        XCTAssertEqual(sqlite.terminationStatus, 0)
    }

    func query(_ sql: String) throws -> String {
        let sqlite = Process()
        let output = Pipe()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = ["-bail", "-cmd", ".timeout 5000", home.appendingPathComponent("harness.db").path, sql]
        sqlite.standardOutput = output
        try sqlite.run()
        let value = output.fileHandleForReading.readDataToEndOfFile()
        sqlite.waitUntilExit()
        XCTAssertEqual(sqlite.terminationStatus, 0)
        return String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let org = try await client.createOrg(name: "Settings Fixture", slug: "settings")
    let project = try await client.createProject(orgSlug: org.slug, key: "OPS", name: "Operations")
    let owner = try await client.orgDetail(orgSlug: org.slug)
    XCTAssertEqual(owner.org.id, org.id)
    XCTAssertEqual(owner.me.role, .owner)
    XCTAssertTrue(owner.me.role.canCreateTeam)
    XCTAssertTrue(owner.members.contains { $0.id == owner.me.id })
    XCTAssertEqual(owner.projects.map(\.id), [project.id])
    XCTAssertEqual(owner.teams.map(\.name), ["Core"])

    try seed("""
    UPDATE members SET role = 'admin' WHERE org_id = (SELECT id FROM orgs WHERE slug = 'settings');
    INSERT INTO positions (id, org_id, title, member_id, is_manager, created_at)
    SELECT 'settings-position', org_id, 'Operations Lead', id, 1, 1
    FROM members WHERE org_id = (SELECT id FROM orgs WHERE slug = 'settings');
    """)
    let team = try await client.createTeam(orgSlug: org.slug, name: "Delivery")
    let admin = try await client.orgDetail(orgSlug: org.slug)
    XCTAssertEqual(admin.me.role, .admin)
    XCTAssertTrue(admin.me.role.canCreateTeam)
    XCTAssertTrue(admin.teams.contains { $0.id == team.id && $0.name == "Delivery" })
    XCTAssertEqual(admin.positions.first?.title, "Operations Lead")
    XCTAssertEqual(admin.positions.first?.memberId, owner.me.id)
    XCTAssertEqual(admin.positions.first?.isManager, true)
    let coreTeam = try XCTUnwrap(admin.teams.first { $0.name == "Core" })
    try await client.addTeamMember(orgSlug: org.slug, teamId: coreTeam.id, memberId: owner.me.id)
    try await client.addTeamMember(orgSlug: org.slug, teamId: coreTeam.id, memberId: owner.me.id)
    XCTAssertEqual(try query("SELECT COUNT(*) FROM team_members WHERE team_id = '\(coreTeam.id)' AND member_id = '\(owner.me.id)';"), "1")

    try seed("UPDATE members SET role = 'viewer' WHERE org_id = (SELECT id FROM orgs WHERE slug = 'settings');")
    let viewer = try await client.orgDetail(orgSlug: org.slug)
    XCTAssertEqual(viewer.me.role, .viewer)
    XCTAssertFalse(viewer.me.role.canCreateTeam)
    do {
        _ = try await client.createTeam(orgSlug: org.slug, name: "Forbidden")
        XCTFail("Viewer created a team")
    } catch {
        XCTAssertEqual(error as? APIError, .forbidden)
    }
    do {
        try await client.addTeamMember(orgSlug: org.slug, teamId: coreTeam.id, memberId: viewer.me.id)
        XCTFail("Viewer added a team member")
    } catch {
        XCTAssertEqual(error as? APIError, .forbidden)
    }

    try seed("UPDATE positions SET member_id = NULL; DELETE FROM members WHERE org_id = (SELECT id FROM orgs WHERE slug = 'settings');")
    do {
        _ = try await client.orgDetail(orgSlug: org.slug)
        XCTFail("Organisation detail stayed readable after membership removal")
    } catch {
        XCTAssertEqual(error as? APIError, .server(status: 404, code: "not_found"))
    }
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

    func testRunAgentCatalogOnZig() async throws {
        let fixture = try await startBackend()
        try await signIn("run-agents@example.test", fixture)
        do {
            _ = try await fixture.client.runAgents()
            XCTFail("Agent catalog exposed to a non-admin")
        } catch {
            XCTAssertEqual(error as? APIError, .forbidden)
        }

        let seed = Process()
        seed.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        seed.arguments = ["-bail", "-cmd", ".timeout 5000", fixture.backend.home.appendingPathComponent("harness.db").path,
                          "UPDATE users SET instance_admin = 1 WHERE email = 'run-agents@example.test'"]
        try seed.run()
        seed.waitUntilExit()
        XCTAssertEqual(seed.terminationStatus, 0)
        let agents = try await fixture.client.runAgents()
        XCTAssertTrue(agents.contains { $0.id == "codex" })
        XCTAssertTrue(agents.contains { $0.id == "claude" })
    }

    func testOrganisationSettingsOnZig() async throws {
        let fixture = try await startBackend()
        try await signIn("settings@example.test", fixture)
        try await checkOrganisationSettings(client: fixture.client, home: fixture.backend.home)
    }

    func testPolicyProposalStatusesRequireSelectedOrganisationAdmin() async throws {
        let fixture = try await startBackend()
        let client = fixture.client
        try await signIn("proposals@example.test", fixture)
        _ = try await client.createOrg(name: "Proposal Fixture", slug: "proposals")
        _ = try await client.createOrg(name: "Viewer Fixture", slug: "viewer")
        let seeder = Process()
        seeder.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        seeder.arguments = [
            "-bail", "-cmd", ".timeout 5000", fixture.backend.home.appendingPathComponent("harness.db").path,
            """
            UPDATE members SET role = 'viewer' WHERE org_id = (SELECT id FROM orgs WHERE slug = 'viewer');
            INSERT INTO orgs (id, slug, name, created_at) VALUES ('outsider', 'outsider', 'Outsider', 1);
            INSERT INTO policy_proposals
                (id, org_id, layer, target_id, key, value, reason, proposed_by, status, decision_reason, created_at)
            SELECT 'proposal-' || statuses.status, orgs.id, 'agent', 'fixture-agent', statuses.key,
                statuses.value, 'Steady usage', 'agent', statuses.status,
                CASE WHEN statuses.status = 'approved' THEN 'Accepted' END, 1700000000000
            FROM orgs CROSS JOIN (
                SELECT 'open' AS status, 'heartbeat.maxRunsPerHour' AS key, '8' AS value
                UNION ALL SELECT 'approved', 'router.allowedRuntimes', '["claude","codex"]'
                UNION ALL SELECT 'rejected', 'router.failover', 'false'
                UNION ALL SELECT 'withdrawn', 'router.allowedRuntimes', 'null'
            ) AS statuses WHERE orgs.slug = 'proposals';
            """,
        ]
        try seeder.run()
        seeder.waitUntilExit()
        XCTAssertEqual(seeder.terminationStatus, 0)
        let expectedValues: [PolicyProposal.Status: PolicyProposal.Value] = [
            .open: .number(8), .approved: .list(["claude", "codex"]), .rejected: .flag(false),
        ]
        for status in PolicyProposal.Status.allCases {
            let proposals = try await client.policyProposals(orgSlug: "proposals", status: status)
            XCTAssertEqual(proposals.map(\.id), ["proposal-\(status.rawValue)"])
            XCTAssertEqual(proposals.first?.status, status)
            XCTAssertEqual(proposals.first?.targetId, "fixture-agent")
            XCTAssertEqual(proposals.first?.value, expectedValues[status])
            XCTAssertEqual(proposals.first?.reason, "Steady usage")
            XCTAssertEqual(proposals.first?.decisionReason, status == .approved ? "Accepted" : nil)
        }
        for (org, expected) in [("viewer", APIError.forbidden), ("outsider", .server(status: 404, code: "not_found"))] {
            do {
                _ = try await client.policyProposals(orgSlug: org, status: .open)
                XCTFail("Policy proposals were accessible in \(org)")
            } catch {
                XCTAssertEqual(error as? APIError, expected)
            }
        }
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

        let instancePanes: [(Pane, MonitorPane)] = [(.usage, .usage), (.logs, .logs)]
        for (pane, monitor) in instancePanes {
            var selection = MonitorSelectionState(pane: pane, runSelection: nil)
            selection.clearMonitorSelection(.runs)
            XCTAssertEqual(selection.pane, pane)
            selection.clearMonitorSelection(monitor)
            XCTAssertNil(selection.pane)
        }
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
        let memberCookie: String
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

    private func startServer(developmentConsoleCodes: Bool = true, seedNow: Bool = false) async throws -> (backend: BackendProcess, client: APIClient, seed: Seed) {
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
        if seedNow {
            let activitySeeder = Process()
            activitySeeder.executableURL = launch.executable
            activitySeeder.arguments = [script, home.path, seed.userId]
            activitySeeder.currentDirectoryURL = serverDir
            try activitySeeder.run()
            activitySeeder.waitUntilExit()
            guard activitySeeder.terminationStatus == 0 else {
                throw fail("Now activity fixture exited with status \(activitySeeder.terminationStatus)")
            }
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

    func testOrganisationSettingsOnBun() async throws {
        let (backend, client, _) = try await startServer()
        try await checkOrganisationSettings(client: client, home: backend.home)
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

    func testNowFetchesWakeupStatusesOnlyForTheSelectedOrganisation() async throws {
        let (_, client, _) = try await startServer(seedNow: true)
        let wakeups = try await client.wakeups(orgSlug: "now")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: wakeups.map { ($0.id, $0.status) }),
                       ["queued": .pending, "working": .started, "finished": .failed])
        XCTAssertNotNil(wakeups.first { $0.id == "working" }?.startedAt)
        XCTAssertNotNil(wakeups.first { $0.id == "finished" }?.endedAt)
        do {
            _ = try await client.wakeups(orgSlug: "other")
            XCTFail("wakeups from an organisation with no membership were visible")
        } catch {
            XCTAssertEqual(error as? APIError, .server(status: 404, code: "not_found"))
        }
    }

    func testHiringReadsSelectedOrganisationAndCandidateReview() async throws {
        let (backend, client, _) = try await startServer()
        let first = try await client.createOrg(name: "Hiring Fixture", slug: "hiring-fixture")
        let second = try await client.createOrg(name: "Other Hiring Fixture", slug: "other-hiring-fixture")
        let seeder = Process()
        seeder.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        seeder.arguments = [
            "-bail", "-cmd", ".timeout 5000", backend.home.appendingPathComponent("harness.db").path,
            """
            INSERT INTO teams (id, org_id, name, created_at)
            SELECT slug || '-team', id, 'Platform', 1 FROM orgs;
            INSERT INTO hire_requests (id, org_id, team_id, requested_by, spec, status, phase_started_at, created_at, updated_at)
            SELECT slug || '-request', id, slug || '-team', 'owner',
                '{"title":"Platform reviewer","specialty":"backend","summary":"Review release changes.","mustHave":["Swift"],"taskTypes":["review"]}',
                'deciding', 1, 1, 1 FROM orgs;
            INSERT INTO profiles (id, org_id, runtime, model, card, created_at, updated_at)
            SELECT 'review-profile', id, 'fake', 'review-model',
                '{"summary":"Reviews release checks.","specialties":["backend"],"strengths":["Swift"],"limits":["Read-only"],"preferredTaskTypes":["review"]}', 1, 1
            FROM orgs WHERE slug = 'hiring-fixture';
            INSERT INTO hire_candidates (id, request_id, profile_id, status, system_score, total)
            VALUES ('review-candidate', 'hiring-fixture-request', 'review-profile', 'answered', 4.25, 4.5);
            INSERT INTO interview_questions (id, request_id, kind, body, created_at)
            VALUES ('review-question', 'hiring-fixture-request', 'base', 'How do you check a release?', 1);
            INSERT INTO interview_answers (question_id, candidate_id, body, created_at)
            VALUES ('review-question', 'review-candidate', 'Verify the packaged build.', 1);
            INSERT INTO scorecards (candidate_id, scorer_id, fit, depth, honesty, notes, created_at)
            VALUES ('review-candidate', 'owner', 5, 4, 5, 'Verified against the package.', 1);
            INSERT INTO hire_reviewers (request_id, member_id, asked) VALUES ('hiring-fixture-request', 'owner', 1);
            UPDATE members SET role = 'viewer' WHERE org_id = (SELECT id FROM orgs WHERE slug = 'hiring-fixture');
            """,
        ]
        try seeder.run()
        seeder.waitUntilExit()
        XCTAssertEqual(seeder.terminationStatus, 0)
        let requests = try await client.hiringRequests(orgSlug: first.slug)
        XCTAssertEqual(requests.map(\.id), ["hiring-fixture-request"])
        let summary = try XCTUnwrap(requests.first)
        XCTAssertEqual(summary.orgId, first.id)
        XCTAssertEqual(summary.status, "deciding")
        XCTAssertEqual(summary.spec.title, "Platform reviewer")

        let request = try await client.hiringRequest(orgSlug: first.slug, id: summary.id)
        XCTAssertEqual(request.spec.mustHave, ["Swift"])
        XCTAssertEqual(request.reviewers.filter(\.asked).count, 1)
        XCTAssertEqual(request.questions.first?.body, "How do you check a release?")
        let candidate = try XCTUnwrap(request.candidates.first)
        XCTAssertEqual(candidate.status, "answered")
        XCTAssertEqual(candidate.total, 4.5)
        XCTAssertEqual(candidate.profile.card?.summary, "Reviews release checks.")
        XCTAssertEqual(candidate.answers.first?.body, "Verify the packaged build.")
        XCTAssertEqual(candidate.scorecards.first?.notes, "Verified against the package.")

        let otherRequests = try await client.hiringRequests(orgSlug: second.slug)
        XCTAssertEqual(otherRequests.map(\.id), ["other-hiring-fixture-request"])
        do {
            _ = try await client.hiringRequest(orgSlug: second.slug, id: request.id)
            XCTFail("Request detail was visible in another organisation")
        } catch {
            XCTAssertEqual(error as? APIError, .server(status: 404, code: "not_found"))
        }
        guard case .running(let port) = backend.state else { throw fail("Hiring fixture stopped") }
        let stranger = APIClient(port: port)
        do {
            _ = try await stranger.hiringRequests(orgSlug: first.slug)
            XCTFail("Request list was visible without a session")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
    }

    func testMemoryListsSearchesAndReadsOnlyVisibleNotes() async throws {
        let (backend, client, seed) = try await startServer()
        let first = try await client.createOrg(name: "Memory Fixture", slug: "memory-fixture")
        let second = try await client.createOrg(name: "Other Memory Fixture", slug: "other-memory-fixture")
        let empty = try await client.memoryNotes(orgSlug: first.slug)
        XCTAssertTrue(empty.isEmpty)

        let body = "# Release notes\nRun the quartz check first."
        for org in [first, second] {
            let url = try XCTUnwrap(URL(string: "\(client.origin)/api/orgs/\(org.slug)/memory/notes"))
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(client.origin, forHTTPHeaderField: "Origin")
            request.setValue(seed.cookie, forHTTPHeaderField: "Cookie")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode([
                "scope": "org", "rel": "release.md", "body": body, "type": "howto",
            ])
            let (responseBody, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201, String(decoding: responseBody, as: UTF8.self))
        }

        let notes = try await client.memoryNotes(orgSlug: first.slug)
        XCTAssertEqual(notes.map(\.title), ["Release notes"])
        let summary = try XCTUnwrap(notes.first)
        let matches = try await client.memoryNotes(orgSlug: first.slug, query: "release&quartz")
        XCTAssertEqual(matches.map(\.id), [summary.id])
        XCTAssertTrue(try XCTUnwrap(matches.first?.snippet).contains("[quartz]"))
        let noMatches = try await client.memoryNotes(orgSlug: first.slug, query: "unmatched")
        XCTAssertTrue(noMatches.isEmpty)

        let note = try await client.memoryNote(orgSlug: first.slug, id: summary.id)
        XCTAssertEqual(note.title, summary.title)
        XCTAssertEqual(note.path, summary.path)
        XCTAssertEqual(note.body.trimmingCharacters(in: .newlines), body)
        do {
            _ = try await client.memoryNote(orgSlug: second.slug, id: summary.id)
            XCTFail("Memory note was readable through a different organisation")
        } catch {
            XCTAssertEqual(error as? APIError, .server(status: 404, code: "not_found"))
        }

        guard case .running(let port) = backend.state else { return XCTFail("not running") }
        let stranger = APIClient(port: port)
        do {
            _ = try await stranger.memoryNotes(orgSlug: first.slug)
            XCTFail("Memory notes were readable without a session")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
        stranger.installSessionCookie(seed.memberCookie)
        do {
            _ = try await stranger.memoryNotes(orgSlug: first.slug)
            XCTFail("Memory notes were readable without organisation membership")
        } catch {
            XCTAssertEqual(error as? APIError, .server(status: 404, code: "not_found"))
        }
    }

    func testUsageOnlyReturnsAuthorizedRowsForTheSelectedGroupingAndRange() async throws {
        let (backend, client, _) = try await startServer()
        let recent = try await client.usage(by: .model, since: Date().addingTimeInterval(-7 * 86_400))
        XCTAssertEqual(recent.map(\.key), ["recent-model"])
        let row = try XCTUnwrap(recent.first)
        XCTAssertEqual(row.inputTokens, 100)
        XCTAssertEqual(row.outputTokens, 25)
        XCTAssertEqual(row.cacheReadTokens, 10)
        XCTAssertEqual(row.cacheWriteTokens, 5)
        XCTAssertEqual(row.events, 1)
        XCTAssertNil(row.reportedCostUsd)

        let allModels = try await client.usage(by: .model)
        XCTAssertEqual(allModels.map(\.key), ["older-model", "recent-model"])
        XCTAssertEqual(allModels.first?.reportedCostUsd, 0.00125)
        let allAgents = try await client.usage(by: .agent)
        XCTAssertEqual(allAgents.map(\.key), ["fixture-agent"])
        XCTAssertEqual(allAgents.first?.inputTokens, 220)
        XCTAssertEqual(allAgents.first?.events, 2)
        XCTAssertNil(allAgents.first?.reportedCostUsd)

        guard case .running(let port) = backend.state else { return XCTFail("not running") }
        do {
            _ = try await APIClient(port: port).usage(by: .agent)
            XCTFail("usage listed without a session")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
    }

    func testLogSearchReturnsBoundedSnippetsAndRequiresAnInstanceAdmin() async throws {
        let (backend, client, seed) = try await startServer()
        let hits = try await client.searchLogs("  native build  ")
        XCTAssertEqual(hits.count, 1)
        let message = try XCTUnwrap(hits.first)
        XCTAssertEqual(message.runId, "run-seeded")
        XCTAssertEqual(message.kind, "message")
        XCTAssertGreaterThan(message.rowid, 0)
        XCTAssertGreaterThan(message.ts, 0)
        XCTAssertTrue(message.snippet.contains("native build completed"))
        XCTAssertLessThanOrEqual(message.snippet.utf16.count, 132)

        let command = try await client.searchLogs("build+status")
        XCTAssertEqual(command.map(\.kind), ["tool_call"])
        XCTAssertNil(command.first?.runId)
        XCTAssertEqual(command.first?.snippet, "printf build+status")
        let empty = try await client.searchLogs("nothing-matches-native-logs")
        XCTAssertTrue(empty.isEmpty)

        guard case .running(let port) = backend.state else { return XCTFail("not running") }
        let otherClient = APIClient(port: port)
        do {
            _ = try await otherClient.searchLogs("native build")
            XCTFail("anonymous search succeeded")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
        otherClient.installSessionCookie(seed.memberCookie)
        do {
            _ = try await otherClient.searchLogs("native build")
            XCTFail("non-admin search succeeded")
        } catch {
            XCTAssertEqual(error as? APIError, .forbidden)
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

        let edited = try await client.editMessage(channelId: channel.id, messageId: first.id, body: "edited root")
        let newest = try await client.messages(channelId: channel.id, limit: 1)
        var refresh = ChatRefresh()
        refresh.receive(#"{"type":"chat","channelId":"\#(channel.id)","messageId":"\#(first.id)"}"#, selection: channel.id)
        let updates = try await refresh.olderUpdates(cached: topLevel, latest: newest) { before, limit in
            try await client.messages(channelId: channel.id, before: before, limit: limit)
        }
        XCTAssertEqual(merged(topLevel, newest + updates).first, edited)

        try await client.markRead(channelId: channel.id)
        let after = try await client.channels(orgSlug: org.slug)
        XCTAssertEqual(after.first { $0.id == channel.id }?.unread, 0)
    }

    func testDirectMessageUsesOrgMemberIDsAndScopedNames() async throws {
        let (_, client, seed) = try await startServer()
        let org = try await client.createOrg(name: "Direct Chat", slug: "direct-chat")
        var request = URLRequest(url: URL(string: "\(client.origin)/api/orgs/\(org.slug)/members/agents")!)
        request.httpMethod = "POST"
        request.setValue(client.origin, forHTTPHeaderField: "Origin")
        request.setValue(seed.cookie, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"agentId":"fake","handle":"chat-peer","displayName":"Chat Peer"}"#.utf8)
        let (body, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201, String(decoding: body, as: UTF8.self))

        let directory = try await client.orgChatMembers(orgSlug: org.slug)
        let peer = try XCTUnwrap(directory.members.first { $0.id != directory.me.id })
        XCTAssertEqual(peer.displayName, "Chat Peer")
        let dm = try await client.openDirectMessage(orgSlug: org.slug, memberId: peer.id)
        let reopened = try await client.openDirectMessage(orgSlug: org.slug, memberId: peer.id)
        XCTAssertEqual(dm.kind, "dm")
        XCTAssertEqual(dm.id, reopened.id)
        let members = try await client.channelMembers(channelId: dm.id)
        XCTAssertEqual(Set(members.map(\.id)), Set([directory.me.id, peer.id]))
        XCTAssertEqual(members.first { $0.id != directory.me.id }?.displayName, "Chat Peer")
    }

    func testMentionInsertsPlainTextAndResolvesInChannelAndThread() async throws {
        let (_, client, seed) = try await startServer()
        let org = try await client.createOrg(name: "Mentions", slug: "mentions")
        var request = URLRequest(url: URL(string: "\(client.origin)/api/orgs/\(org.slug)/members/agents")!)
        request.httpMethod = "POST"
        request.setValue(client.origin, forHTTPHeaderField: "Origin")
        request.setValue(seed.cookie, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"agentId":"fake","handle":"chat-peer","displayName":"Chat Peer"}"#.utf8)
        let (responseBody, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201, String(decoding: responseBody, as: UTF8.self))

        let directory = try await client.orgChatMembers(orgSlug: org.slug)
        let peer = try XCTUnwrap(directory.members.first { $0.id != directory.me.id })
        XCTAssertEqual(peer.displayName, "Chat Peer")
        let channel = try await client.createGroup(orgSlug: org.slug, name: "Team Chat", memberIds: [peer.id])
        let privateChannel = try await client.createGroup(orgSlug: org.slug, name: "Private Chat")
        let privateMembers = try await client.channelMembers(channelId: privateChannel.id)
        XCTAssertEqual(privateMembers.map(\.id), [directory.me.id])
        let candidates = try await client.channelMembers(channelId: channel.id)
        XCTAssertEqual(Set(candidates.map(\.id)), Set([directory.me.id, peer.id]))
        let candidate = try XCTUnwrap(candidates.first { $0.id == peer.id })
        XCTAssertNil(MentionQuery("name@cha", selection: NSRange(location: 8, length: 0)))

        let draft = "👩🏽‍💻 @cha-peer after"
        let caret = NSRange(location: "👩🏽‍💻 @cha".utf16.count, length: 0)
        let mention = try XCTUnwrap(MentionQuery(draft, selection: caret))
        XCTAssertEqual(mention.suggestions(from: candidates).map(\.id), [peer.id])
        let collision = try JSONDecoder().decode(ChatMember.self, from: Data(
            #"{"id":"other-org-peer","handle":"chat-peer","displayName":"Other peer"}"#.utf8
        ))
        XCTAssertTrue(mention.suggestions(from: candidates + [collision]).isEmpty)
        let (body, selection) = mention.inserting(candidate.handle, into: draft)
        XCTAssertEqual(body, "👩🏽‍💻 @chat-peer after")
        XCTAssertEqual(selection, NSRange(location: "👩🏽‍💻 @chat-peer".utf16.count, length: 0))
        let first = try await client.postMessage(channelId: channel.id, body: body)
        let reply = try await client.postMessage(channelId: channel.id, body: body, threadRootId: first.id)
        XCTAssertEqual(first.body, body)
        XCTAssertEqual(first.mentions, [peer.id])
        XCTAssertEqual(reply.mentions, [peer.id])
        let revised = "  edited reply  "
        let edited = try await client.editMessage(channelId: channel.id, messageId: reply.id, body: revised)
        XCTAssertEqual(edited.id, reply.id)
        XCTAssertEqual(edited.authorId, reply.authorId)
        XCTAssertEqual(edited.threadRootId, first.id)
        XCTAssertEqual(edited.createdAt, reply.createdAt)
        XCTAssertNotNil(edited.editedAt)
        XCTAssertTrue(edited.mentions.isEmpty)
        let updatedRoot = try await client.editMessage(channelId: channel.id, messageId: first.id, body: "edited @chat-peer")
        XCTAssertEqual(updatedRoot.id, first.id)
        XCTAssertEqual(updatedRoot.replyCount, 1)
        XCTAssertEqual(updatedRoot.mentions, [peer.id])
        let replies = try await client.messages(channelId: channel.id, thread: first.id)
        XCTAssertEqual(replies.map(\.body), [revised])
        do {
            _ = try await client.editMessage(channelId: privateChannel.id, messageId: reply.id, body: "wrong scope")
            XCTFail("Editing a message through a different channel succeeded")
        } catch {
            guard case .server(let status, _) = error as? APIError else { return XCTFail("unexpected error \(error)") }
            XCTAssertEqual(status, 404)
        }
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
