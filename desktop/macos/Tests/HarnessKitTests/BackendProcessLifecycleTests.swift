import Foundation
import XCTest
@testable import HarnessKit

@MainActor
final class BackendProcessLifecycleTests: XCTestCase {
    private func backend(mode: String) throws -> BackendProcess {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appendingPathComponent("../../code").standardized
        let bun = try BackendLaunch.bun(serverDir: directory, developmentConsoleCodes: false)
        let launch = BackendLaunch(executable: bun.executable,
                                   arguments: [root.appendingPathComponent("Tests/support/lifecycle-backend.ts").path],
                                   directory: directory, environment: ["LIFECYCLE_MODE": mode])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-lifecycle-\(UUID().uuidString)")
        let backend = BackendProcess(home: home, launch: launch)
        addTeardownBlock { @MainActor in
            XCTAssertTrue(backend.stop())
            try? FileManager.default.removeItem(at: home)
        }
        return backend
    }

    private func waitForPID(_ backend: BackendProcess) async throws -> Int32 {
        for _ in 0..<100 {
            if let pid = backend.pid,
               let paths = try? FileManager.default.contentsOfDirectory(at: backend.home, includingPropertiesForKeys: nil),
               paths.contains(where: { $0.lastPathComponent.hasPrefix("pid-") && (try? String(contentsOf: $0, encoding: .utf8)) == String(pid) }) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "BackendProcessLifecycleTests", code: 1)
    }

    func testCancelledStartupReapsChildBeforeReturning() async throws {
        let backend = try backend(mode: "silent")
        let startup = Task { await backend.start() }
        let pid = try await waitForPID(backend)
        startup.cancel()
        await startup.value
        XCTAssertNil(backend.pid)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        guard case .failed = backend.state else { return XCTFail("cancelled startup state: \(backend.state)") }
        try await Task.sleep(for: .milliseconds(100))
        guard case .failed = backend.state else { return XCTFail("termination replaced startup failure: \(backend.state)") }
    }

    func testRetiredStartupCannotCancelReplacement() async throws {
        let backend = try backend(mode: "silent")
        let first = Task { await backend.start() }
        let firstPID = try await waitForPID(backend)
        XCTAssertTrue(backend.stop())
        let replacement = Task { await backend.start() }
        let replacementPID = try await waitForPID(backend)
        XCTAssertNotEqual(firstPID, replacementPID)
        first.cancel()
        await first.value
        await replacement.value
        guard case .running = backend.state else { return XCTFail("replacement state: \(backend.state)") }
        XCTAssertEqual(backend.pid, replacementPID)
        XCTAssertEqual(backend.health?.instanceId, "lifecycle-2")
    }

    func testCancellationDuringHealthProbeCannotReportRunning() async throws {
        let backend = try backend(mode: "ready")
        let startup = Task { await backend.start() }
        let pid = try await waitForPID(backend)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: backend.home.appendingPathComponent("health-1").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: backend.home.appendingPathComponent("health-1").path))
        startup.cancel()
        await startup.value
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        XCTAssertEqual(kill(pid, 0), -1)
        guard case .failed = backend.state else { return XCTFail("cancelled health state: \(backend.state)") }
    }

    func testQueuedRetiredOutputCannotChangeReplacementReadinessOrEmailFailures() async throws {
        let backend = try backend(mode: "ready")
        await backend.start()
        guard case .running = backend.state else { return XCTFail("first generation state: \(backend.state)") }
        XCTAssertTrue(backend.stop())
        await backend.start()
        guard case .running = backend.state else { return XCTFail("replacement state: \(backend.state)") }
        XCTAssertEqual(backend.health?.instanceId, "lifecycle-2")
        XCTAssertEqual(backend.emailCodeDeliveryFailureCount, 0)
        XCTAssertTrue(backend.log.contains("retired lifecycle generation 1"))
        XCTAssertTrue(backend.log.contains("email code delivery failed"))
        let retainedLog = backend.log
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(backend.log, retainedLog)
        XCTAssertEqual(backend.emailCodeDeliveryFailureCount, 0)
    }

    func testStopRetainsCurrentChildFinalRedactedDiagnostics() async throws {
        let backend = try backend(mode: "ready")
        await backend.start()
        guard case .running = backend.state else { return XCTFail("first generation state: \(backend.state)") }
        XCTAssertTrue(backend.stop())
        XCTAssertEqual(backend.state, .stopped)
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        XCTAssertTrue(backend.log.contains("retired lifecycle generation 1"))
        XCTAssertTrue(backend.log.contains("email code delivery failed"))
        XCTAssertTrue(backend.log.contains("final shutdown stderr 1"))
        XCTAssertTrue(backend.log.contains("email sign-in code hidden outside development console mode"))
        XCTAssertFalse(backend.log.contains(where: { $0.contains("123456") }))
        XCTAssertEqual(backend.emailCodeDeliveryFailureCount, 0)
    }

    func testEarlyExitRetainsUnterminatedStderrTail() async throws {
        let backend = try backend(mode: "early-exit")
        await backend.start()
        guard case .failed = backend.state else { return XCTFail("early exit state: \(backend.state)") }
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        XCTAssertTrue(backend.log.contains("fatal startup stderr tail"))
        let retainedLog = backend.log
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(backend.log, retainedLog)
    }

    func testMissingExecutableFailsWithoutRetainingProcess() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-missing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let launch = BackendLaunch(executable: home.appendingPathComponent("missing"), arguments: [], directory: nil)
        let backend = BackendProcess(home: home, launch: launch)
        await backend.start()
        XCTAssertNil(backend.pid)
        guard case .failed = backend.state else { return XCTFail("missing executable state: \(backend.state)") }
        XCTAssertTrue(backend.stop())
    }

    func testUnexpectedExitClearsHealthBeforeRestart() async throws {
        let backend = try backend(mode: "ready")
        await backend.start()
        let pid = try XCTUnwrap(backend.pid)
        XCTAssertNotNil(backend.health)
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        for _ in 0..<100 {
            if backend.pid == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        await backend.start()
        guard case .running = backend.state else { return XCTFail("restart state: \(backend.state)") }
        XCTAssertEqual(backend.health?.instanceId, "lifecycle-2")
    }
}
