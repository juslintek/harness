import Foundation
import HarnessKit
import XCTest
@testable import HarnessMac

@MainActor
final class BackendReplacementModelTests: XCTestCase {
    func testVerifiedSameOriginReplacementRetainsCookieAndFencesOldRefresh() async throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let code = package.appendingPathComponent("../../code").standardized
        let bun = try BackendLaunch.bun(serverDir: code, developmentConsoleCodes: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harness-replacement-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let script = #"""
        const root = process.env.FENCE_ROOT;
        let reads = 0;
        const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
          const path = new URL(request.url).pathname;
          if (path === "/api/health") return Response.json({ ok: true, instanceId: "fixture", version: "fixture" });
          if (path === "/api/auth/sessions") return Response.json([]);
          if (path === "/api/auth/me") {
            const read = ++reads;
            const cookiePresent = request.headers.get("cookie")?.includes("harness_session=synthetic-fixture-session") === true;
            await Bun.write(`${root}/request-${read}`, String(cookiePresent));
            if (read === 1) while (!(await Bun.file(`${root}/release`).exists())) await Bun.sleep(5);
            const id = read === 1 ? "old" : "new";
            return Response.json({ user: { id, email: `${id}@example.test`, name: id, instanceAdmin: false, createdAt: 1 }, session: { id: `${id}-session`, method: "email", stepUpAt: null, stepUpFresh: false }, orgs: [] });
          }
          return Response.json({ error: "not_found" }, { status: 404 });
        }});
        console.log(`listening on http://127.0.0.1:${server.port}`);
        """#
        let backend = BackendProcess(home: root.appendingPathComponent("home"), launch: BackendLaunch(executable: bun.executable,
            arguments: ["-e", script], directory: code, environment: ["FENCE_ROOT": root.path]))
        defer { _ = backend.stop(); try? FileManager.default.removeItem(at: root) }
        await backend.start()
        guard case .running(let port) = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let client = APIClient(port: port)
        client.installSessionCookie("harness_session=synthetic-fixture-session")
        let model = AppModel(backend: backend, client: client)
        let oldGeneration = model.sessionGeneration
        let staleRefresh = Task { await model.refresh() }
        let firstDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("request-1").path) {
            guard ContinuousClock.now < firstDeadline else { return XCTFail("first refresh did not start") }
            try await Task.sleep(for: .milliseconds(5))
        }
        model.backendReplaced(port: port)
        XCTAssertTrue(model.client === client)
        XCTAssertFalse(model.isCurrent(client, generation: oldGeneration))
        let refreshDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while model.me?.user.id != "new" {
            guard ContinuousClock.now < refreshDeadline else { return XCTFail(model.errorMessage ?? "replacement refresh did not finish") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.me?.session.id, "new-session")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("request-2"), encoding: .utf8), "true")
        try Data().write(to: root.appendingPathComponent("release"))
        await staleRefresh.value
        XCTAssertEqual(model.me?.user.id, "new")
        XCTAssertEqual(model.me?.session.id, "new-session")
        XCTAssertTrue(model.client === client)
    }

    func testUnexpectedReplacementOriginClearsClientAndInvalidatesGeneration() {
        let client = APIClient(port: 41001)
        let model = AppModel(client: client)
        model.backendReplaced(port: 41002)
        XCTAssertNil(model.client)
        XCTAssertFalse(model.isCurrent(client, generation: 0))
        XCTAssertNotNil(model.errorMessage)
    }
}
