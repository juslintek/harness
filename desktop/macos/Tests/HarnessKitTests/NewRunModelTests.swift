import HarnessKit
import XCTest
@testable import HarnessMac

@MainActor
final class NewRunModelTests: XCTestCase {
    private struct Receipt: Decodable {
        let submissions: Int
        let browserRequests: Int
        let decisions: Int
        let stops: Int
        let body: [String: String]?
    }

    private func startFixture(deferBrowserCallback: Bool = false) async throws -> (AppModel, APIClient) {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let candidates = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        let bun = try XCTUnwrap(candidates.map { URL(fileURLWithPath: $0).appendingPathComponent("bun") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) })
        let script = #"""
        const id = "A".repeat(43), code = "B".repeat(42) + "A";
        const user = {id: "admin", name: "Fixture", email: "fixture@example.test", createdAt: 1, instanceAdmin: true};
        const session = {id: "current-session", method: "email", stepUpAt: null, stepUpFresh: false};
        let submissions = 0, browserRequests = 0, decisions = 0, stops = 0, body = null, grant, resumeStart;
        const stalled = new Promise(resolve => resumeStart = resolve);
        const server = Bun.serve({hostname: "127.0.0.1", port: Number(process.env.HARNESS_PORT), async fetch(request) {
          const path = new URL(request.url).pathname;
          if (path === "/api/health") return Response.json({ok: true, instanceId: "fixture", version: "test"});
          if (path === "/fixture/receipt") return Response.json({submissions, browserRequests, decisions, stops, body});
          if (path === "/fixture/browser-release") {
            await fetch(`${grant.callbackUri}?code=${code}&state=${grant.state}`).catch(() => {});
            return Response.json({ok: true});
          }
          if (path === "/fixture/release") { resumeStart(); return Response.json({ok: true}); }
          if (request.headers.get("cookie") !== "harness_session=fixture") return new Response(null, {status: 401});
          if (path === "/api/auth/me") return Response.json({user, session, orgs: []});
          if (path === "/api/auth/sessions") return Response.json([]);
          if (path === "/api/auth/logout") return Response.json({ok: true});
          if (path === "/api/agents") return Response.json([
            {id: "available", name: "Available", installed: true, enabled: true, models: [{id: "fixture-model", name: "Fixture model"}]},
            {id: "unlinked", name: "Unlinked", installed: true, enabled: false, models: []},
            {id: "missing", name: "Missing", installed: false, enabled: true, models: []}
          ]);
          if (path === "/api/runs" && request.method === "POST") {
            submissions++;
            body = await request.json();
            if (body.prompt === "hold for sign-out") await stalled;
            else if (!session.stepUpFresh) return Response.json({error: "step_up_required"}, {status: 403});
            return Response.json({id: "fixture-run"}, {status: 201});
          }
          if (path === "/api/runs/fixture-run") return Response.json({
            run: {id: "fixture-run", agentId: body.agentId, repo: body.repo, model: body.model,
                  prompt: body.prompt, state: "queued", createdAt: 1, inputTokens: 0, outputTokens: 0},
            events: []
          });
          if (path === "/api/approvals/fixture-approval") {
            decisions++;
            if (!session.stepUpFresh) return Response.json({error: "step_up_required"}, {status: 403});
            return Response.json({id: "fixture-approval", runId: "fixture-run", command: "fixture command",
                                  status: "approved", createdAt: 1, expiresAt: Date.now() + 60_000});
          }
          if (path === "/api/runs/fixture-run/kill") {
            stops++;
            if (!session.stepUpFresh) return Response.json({error: "step_up_required"}, {status: 403});
            return Response.json({ok: true});
          }
          if (path === "/api/auth/desktop/requests" && request.method === "POST") {
            browserRequests++;
            grant = await request.json();
            if (grant.purpose !== "step_up") return Response.json({error: "invalid_body"}, {status: 400});
            if (process.env.DEFER_BROWSER_CALLBACK !== "1") {
              queueMicrotask(() => fetch(`${grant.callbackUri}?code=${code}&state=${grant.state}`));
            }
            return Response.json({requestId: id, authorizationUrl: `http://localhost:${server.port}/#/desktop/authorize/${id}`, expiresAt: Date.now() + 60_000}, {status: 201});
          }
          if (path === "/api/auth/desktop/redeem" && request.method === "POST") {
            const redeemed = await request.json();
            if (redeemed.code !== code || redeemed.state !== grant.state || redeemed.callbackUri !== grant.callbackUri) {
              return Response.json({error: "invalid_grant"}, {status: 400});
            }
            session.stepUpAt = Date.now();
            session.stepUpFresh = true;
            return Response.json({ok: true});
          }
          return Response.json({error: "not_found"}, {status: 404});
        }});
        console.log(`listening on http://127.0.0.1:${server.port}`);
        """#
        let launch = BackendLaunch(executable: bun, arguments: ["-e", script], directory: nil,
                                   environment: ["DEFER_BROWSER_CALLBACK": deferBrowserCallback ? "1" : "0"])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-new-run-\(UUID().uuidString)")
        let backend = BackendProcess(home: home, launch: launch)
        addTeardownBlock { @MainActor in
            _ = backend.stop()
            try? FileManager.default.removeItem(at: home)
        }
        await backend.start()
        let runningPort: Int?
        if case .running(let port) = backend.state { runningPort = port } else { runningPort = nil }
        let port = try XCTUnwrap(runningPort, backend.log.joined(separator: "\n"))
        let client = APIClient(port: port)
        client.installSessionCookie("harness_session=fixture")
        let app = AppModel(backend: backend, client: client)
        await app.refresh()
        XCTAssertTrue(app.me?.user.instanceAdmin == true)
        return (app, client)
    }

    private func prepareDraft(_ app: AppModel, prompt: String) async -> NewRunDraft {
        let draft = app.newRun
        draft.isPresented = true
        await app.loadRunAgents(canActNow: { app.me?.user.instanceAdmin == true },
                                onAuthorizationFailure: { XCTFail("Unexpected access error: \($0)") })
        XCTAssertEqual(draft.agents.map(\.id), ["available"])
        XCTAssertEqual(draft.agents.first?.models.map(\.id), ["fixture-model"])
        draft.agentID = "available"
        draft.repository = "/fixture repo"
        draft.prompt = prompt
        return draft
    }

    private func receipt(_ client: APIClient) async throws -> Receipt {
        try JSONDecoder().decode(Receipt.self, from: await client.get("/fixture/receipt"))
    }

    func testStepUpPreservesDraftAndRequiresExplicitSecondSubmit() async throws {
        let (app, client) = try await startFixture()
        let draft = await prepareDraft(app, prompt: "Keep both lines\n in this prompt.")
        draft.model = " fixture-model "
        let generation = app.sessionGeneration
        let authorize: @Sendable (URL) throws -> Void = { url in
            XCTAssertTrue(url.absoluteString.contains("/#/desktop/authorize/"))
        }
        var selected: [String] = []
        func start() async {
            await app.startRunFromDraft(
                canActNow: { app.me?.user.instanceAdmin == true && app.newRun === draft },
                openBrowser: authorize, onAuthorizationFailure: { XCTFail("Unexpected access error: \($0)") },
                onCreated: { selected.append($0) }
            )
        }

        draft.repository = "relative"
        await start()
        let invalid = try await receipt(client)
        XCTAssertEqual(invalid.submissions, 0)
        XCTAssertNotNil(draft.submitError)
        draft.repository = "/fixture repo"
        await start()
        let challenged = try await receipt(client)
        XCTAssertEqual(challenged.submissions, 1)
        XCTAssertEqual(challenged.browserRequests, 1)
        XCTAssertTrue(draft.isPresented)
        XCTAssertTrue(app.newRun === draft)
        XCTAssertGreaterThan(app.sessionGeneration, generation)
        XCTAssertEqual(app.me?.session.id, "current-session")
        XCTAssertTrue(app.me?.session.stepUpFresh == true)
        XCTAssertFalse(draft.needsVerification)
        XCTAssertEqual(draft.agentID, "available")
        XCTAssertEqual(draft.repository, "/fixture repo")
        XCTAssertEqual(draft.prompt, "Keep both lines\n in this prompt.")
        XCTAssertEqual(draft.model, " fixture-model ")
        XCTAssertTrue(selected.isEmpty)

        let first = Task { await start() }
        let second = Task { await start() }
        await first.value
        await second.value
        let completed = try await receipt(client)
        XCTAssertEqual(completed.submissions, 2)
        XCTAssertEqual(completed.browserRequests, 1)
        XCTAssertEqual(completed.body, [
            "agentId": "available", "repo": "/fixture repo",
            "prompt": "Keep both lines\n in this prompt.", "model": "fixture-model"
        ])
        XCTAssertEqual(selected, ["fixture-run"])
        XCTAssertEqual(draft.createdRunID, "fixture-run")
        XCTAssertTrue(draft.prompt.isEmpty)
        XCTAssertFalse(draft.isPresented)
        let detail = try await client.run(id: "fixture-run")
        XCTAssertEqual(detail.run.id, selected.first)
        XCTAssertEqual(detail.run.prompt, completed.body?["prompt"])
    }

    func testContextualVerificationRequiresExplicitApprovalAndStop() async throws {
        let (app, client) = try await startFixture()
        for action in ["approval", "stop"] {
            do {
                if action == "approval" { _ = try await client.decideApproval(id: "fixture-approval", approve: true) }
                else { try await client.killRun(id: "fixture-run") }
                XCTFail("The unchanged session must require verification")
            } catch APIError.stepUpRequired {
            }
        }
        let generation = app.sessionGeneration
        await app.verifyMonitorAction(
            client: client, canActNow: { app.isCurrent(client, generation: generation) },
            openBrowser: { url in XCTAssertTrue(url.absoluteString.contains("/#/desktop/authorize/")) }
        )
        let verified = try await receipt(client)
        XCTAssertEqual(verified.decisions, 1)
        XCTAssertEqual(verified.stops, 1)
        XCTAssertEqual(verified.submissions, 0)
        XCTAssertEqual(verified.browserRequests, 1)
        XCTAssertGreaterThan(app.sessionGeneration, generation)
        XCTAssertTrue(app.client === client)
        XCTAssertEqual(app.me?.session.id, "current-session")
        XCTAssertTrue(app.me?.session.stepUpFresh == true)
        XCTAssertFalse(app.authorizingInBrowser)
        await app.verifyMonitorAction(
            client: client, canActNow: { app.isCurrent(client, generation: generation) },
            openBrowser: { _ in XCTFail("The old monitor generation must not open another browser") }
        )

        let approval = try await client.decideApproval(id: "fixture-approval", approve: true)
        try await client.killRun(id: "fixture-run")
        XCTAssertEqual(approval.status, "approved")
        let completed = try await receipt(client)
        XCTAssertEqual(completed.decisions, 2)
        XCTAssertEqual(completed.stops, 2)
        XCTAssertEqual(completed.browserRequests, 1)
    }

    func testContextualVerificationRejectsOldClientAndUnavailableAction() async throws {
        let (app, client) = try await startFixture()
        await app.verifyMonitorAction(client: APIClient(port: 41003), canActNow: { true },
                                      openBrowser: { _ in XCTFail("The old client must not open a browser") })
        await app.verifyMonitorAction(client: client, canActNow: { false },
                                      openBrowser: { _ in XCTFail("An unavailable action must not open a browser") })
        let rejected = try await receipt(client)
        XCTAssertEqual(rejected.browserRequests, 0)
        XCTAssertFalse(app.authorizingInBrowser)
        XCTAssertFalse(app.me?.session.stepUpFresh == true)
    }

    func testCancelledContextualVerificationDoesNotPerformAnAction() async throws {
        let (app, client) = try await startFixture(deferBrowserCallback: true)
        let generation = app.sessionGeneration
        let verification = Task {
            await app.verifyMonitorAction(client: client,
                                          canActNow: { app.isCurrent(client, generation: generation) },
                                          openBrowser: { _ in })
        }
        var pending = try await receipt(client)
        for _ in 0..<100 where pending.browserRequests == 0 {
            try await Task.sleep(for: .milliseconds(10))
            pending = try await receipt(client)
        }
        XCTAssertEqual(pending.browserRequests, 1)
        XCTAssertTrue(app.authorizingInBrowser)
        app.cancelBrowserAuthorization()
        await verification.value
        XCTAssertFalse(app.authorizingInBrowser)
        XCTAssertFalse(app.me?.session.stepUpFresh == true)
        _ = try await client.get("/fixture/browser-release")
        XCTAssertFalse(app.me?.session.stepUpFresh == true)
        let cancelled = try await receipt(client)
        XCTAssertEqual(cancelled.decisions, 0)
        XCTAssertEqual(cancelled.stops, 0)
        XCTAssertEqual(cancelled.submissions, 0)
    }

    func testPendingContextualVerificationCannotRestoreSignedOutSession() async throws {
        let (app, client) = try await startFixture(deferBrowserCallback: true)
        let generation = app.sessionGeneration
        let verification = Task {
            await app.verifyMonitorAction(client: client,
                                          canActNow: { app.isCurrent(client, generation: generation) },
                                          openBrowser: { _ in })
        }
        var pending = try await receipt(client)
        for _ in 0..<100 where pending.browserRequests == 0 {
            try await Task.sleep(for: .milliseconds(10))
            pending = try await receipt(client)
        }
        XCTAssertEqual(pending.browserRequests, 1)
        XCTAssertTrue(app.authorizingInBrowser)
        await app.signOut()
        _ = try await client.get("/fixture/browser-release")
        await verification.value
        XCTAssertNil(app.me)
        XCTAssertFalse(app.authorizingInBrowser)
        let stale = try await receipt(client)
        XCTAssertEqual(stale.decisions, 0)
        XCTAssertEqual(stale.stops, 0)
        XCTAssertEqual(stale.submissions, 0)
    }

    func testLateCreationReceiptCannotOpenRunAfterSignOut() async throws {
        let (app, client) = try await startFixture()
        let draft = await prepareDraft(app, prompt: "hold for sign-out")
        let start = Task {
            await app.startRunFromDraft(
                canActNow: { app.me?.user.instanceAdmin == true && app.newRun === draft },
                openBrowser: { _ in XCTFail("This fixture never challenges") },
                onAuthorizationFailure: { XCTFail("Unexpected access error: \($0)") },
                onCreated: { _ in XCTFail("The old session opened its run after sign-out") }
            )
        }
        var pending = try await receipt(client)
        for _ in 0..<100 where pending.submissions == 0 {
            try await Task.sleep(for: .milliseconds(10))
            pending = try await receipt(client)
        }
        XCTAssertEqual(pending.submissions, 1)
        await app.signOut()
        _ = try await client.get("/fixture/release")
        await start.value
        XCTAssertNil(app.me)
        XCTAssertFalse(app.newRun === draft)
        XCTAssertFalse(app.newRun.isPresented)
        XCTAssertTrue(app.newRun.prompt.isEmpty)
        XCTAssertNil(app.newRun.createdRunID)
    }
}
