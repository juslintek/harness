import Darwin
import Foundation
import XCTest
@testable import HarnessKit

@MainActor
final class BackendControlTests: XCTestCase {
    private struct Peer {
        let process: Process
        let input: Pipe
        let receipt: URL

        func proceed() throws {
            try input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
        }
    }

    private func server(timeout: Duration = .seconds(2)) throws -> BackendControlServer {
        let server = BackendControlServer(timeout: timeout)
        _ = try server.start()
        addTeardownBlock { @MainActor in server.shutdown() }
        return server
    }

    private func peer(_ server: BackendControlServer, generation: UInt64 = 1, mode: String = "valid") async throws -> Peer {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("support/control-startup-peer.py")
        let receipt = FileManager.default.temporaryDirectory.appendingPathComponent("control-peer-\(UUID().uuidString).json")
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, server.endpoint!.path, server.endpoint!.epoch, String(generation), mode, receipt.path]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        addTeardownBlock { @MainActor in
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: receipt)
        }
        let peer = Peer(process: process, input: input, receipt: receipt)
        _ = try await wait(peer, phase: "launched")
        return peer
    }

    private func wait(_ peer: Peer, phase: String) async throws -> [String: Any] {
        for _ in 0..<600 {
            if let bytes = try? Data(contentsOf: peer.receipt),
               let receipt = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
               receipt["phase"] as? String == phase { return receipt }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "BackendControlTests.wait.\(phase)", code: 1)
    }

    func testOwnedLiveChildReadinessAndPrivateEndpoint() async throws {
        let server = try server()
        let endpoint = server.endpoint!
        XCTAssertLessThan(endpoint.path.utf8.count, 104)
        XCTAssertEqual(endpoint.epoch.count, 32)
        var attributes = stat()
        XCTAssertEqual(lstat(endpoint.path, &attributes), 0)
        XCTAssertEqual(attributes.st_mode & 0o777, 0o600)
        XCTAssertEqual(lstat(URL(fileURLWithPath: endpoint.path).deletingLastPathComponent().path, &attributes), 0)
        XCTAssertEqual(attributes.st_mode & 0o777, 0o700)
        let child = try await peer(server)
        var readiness: BackendControlServer.Readiness?
        server.onReady = { readiness = $0 }
        try server.register(child.process, generation: 1)
        try child.proceed()
        let receipt = try await wait(child, phase: "ready")
        XCTAssertTrue(readiness?.process === child.process)
        XCTAssertEqual(readiness?.generation, 1)
        XCTAssertEqual(readiness?.port, 12345)
        XCTAssertEqual(readiness?.version, "fixture")
        XCTAssertNil(readiness?.commit)
        XCTAssertEqual(receipt["inheritedSockets"] as? [Int], [])
        let acknowledgement = try XCTUnwrap(receipt["acknowledgement"] as? [String: Any])
        XCTAssertEqual(Set(acknowledgement.keys), ["v", "op", "epoch", "tx", "generation", "seq", "body"])
        XCTAssertEqual(acknowledgement["op"] as? String, "HELLO_ACK")
        XCTAssertEqual((acknowledgement["body"] as? [String: Any])?.count, 0)
        XCTAssertEqual((receipt["readyAcknowledgement"] as? [String: Any])?["op"] as? String, "ACTIVE_READY_ACK")
        server.shutdown()
        XCTAssertFalse(FileManager.default.fileExists(atPath: endpoint.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: endpoint.path).deletingLastPathComponent().path))
        XCTAssertTrue(child.process.isRunning)
    }

    func testMetadataAndFrameSizeBoundaries() async throws {
        for mode in ["commit40", "commit64", "unicode-boundary", "max-frame", "string-punctuation"] {
            let server = try server()
            let child = try await peer(server, mode: mode)
            var readiness: BackendControlServer.Readiness?
            server.onReady = { readiness = $0 }
            try server.register(child.process, generation: 1)
            try child.proceed()
            _ = try await wait(child, phase: "ready")
            XCTAssertTrue(readiness?.process === child.process, mode)
            if mode.hasPrefix("commit") {
                XCTAssertEqual(readiness?.commit?.count, Int(mode.dropFirst(6)), mode)
            }
            if mode == "unicode-boundary" { XCTAssertEqual(readiness?.version.unicodeScalars.count, 128) }
            let sibling = try await peer(server, generation: 2, mode: "idle")
            let receipt = try await wait(sibling, phase: "launched")
            XCTAssertEqual(receipt["inheritedSockets"] as? [Int], [], mode)
            server.shutdown()
        }
    }

    func testCompleteMalformedJSONRejectsBeforeReadiness() async throws {
        let modes = ["hello-trailing-envelope", "hello-trailing-body", "hello-trailing-space",
                     "ready-trailing-envelope", "ready-trailing-body", "ready-trailing-space",
                     "hello-leading-comma", "hello-double-comma", "hello-block-comment"]
        for mode in modes {
            let server = try server()
            let child = try await peer(server, mode: mode)
            var readiness = false
            server.onReady = { _ in readiness = true }
            try server.register(child.process, generation: 1)
            try child.proceed()
            var terminalPhase: String?
            for _ in 0..<600 {
                if let bytes = try? Data(contentsOf: child.receipt),
                   let receipt = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                   let phase = receipt["phase"] as? String, ["ready", "rejected"].contains(phase) {
                    terminalPhase = phase
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(terminalPhase, "rejected", mode)
            XCTAssertFalse(readiness, mode)
            server.shutdown()
        }
    }

    func testDroppingServerCleansOwnedEndpoint() async throws {
        var server: BackendControlServer? = BackendControlServer()
        let endpoint = try server!.start()
        try await Task.sleep(for: .milliseconds(20))
        server = nil
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(FileManager.default.fileExists(atPath: endpoint.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: endpoint.path).deletingLastPathComponent().path))
    }

    func testSiblingWithCorrectCorrelationIsDiagnosticOnly() async throws {
        let server = try server()
        let owned = try await peer(server, mode: "idle")
        let sibling = try await peer(server)
        var ready = false
        var diagnostic = false
        server.onReady = { _ in ready = true }
        server.onFailure = { failure in
            if case .unregisteredPeer = failure.origin { diagnostic = true }
        }
        try server.register(owned.process, generation: 1)
        try sibling.proceed()
        _ = try await wait(sibling, phase: "rejected")
        XCTAssertFalse(ready)
        XCTAssertTrue(diagnostic)
        try owned.proceed()
    }

    func testMalformedFramesAndEnvelopesFailClosed() async throws {
        let modes = ["oversized", "zero", "partial-close", "partial-header", "partial-body", "bom", "utf8", "duplicate", "nested-duplicate",
                     "unknown", "bool", "fraction", "string-number", "epoch", "generation", "tx", "ack", "invalid-json",
                     "trailing-json", "pipeline", "ready-bool", "ready-unknown", "ready-version", "ready-uuid", "decimal-integer", "exponent-integer", "negative", "max-number", "protocol-bool",
                     "commit", "empty-version", "long-version", "ready-commit", "ready-float", "ready-zero", "ready-high"]
        for mode in modes {
            let server = try server(timeout: .milliseconds(200))
            let child = try await peer(server, mode: mode)
            var readiness = false
            var failure: BackendControlServer.Failure?
            server.onReady = { _ in readiness = true }
            server.onFailure = { failure = $0 }
            try server.register(child.process, generation: 1)
            try child.proceed()
            _ = try await wait(child, phase: "rejected")
            XCTAssertFalse(readiness, mode)
            guard case .registered(let process, let generation, let epoch) = failure?.origin else {
                XCTFail("missing registered failure for \(mode): \(String(describing: failure?.error))")
                continue
            }
            XCTAssertTrue(process === child.process, mode)
            XCTAssertEqual(generation, 1, mode)
            XCTAssertEqual(epoch, server.endpoint?.epoch, mode)
            if ["partial-header", "partial-body"].contains(mode) { XCTAssertEqual(failure?.error, .timeout, mode) }
            server.shutdown()
            try? child.input.fileHandleForWriting.close()
            child.process.waitUntilExit()
        }
    }

    func testNoReconnectOrReplayAndPostReadyReadsAreBounded() async throws {
        for mode in ["replay", "reconnect", "post-ready-partial"] {
            let server = try server(timeout: .milliseconds(200))
            let child = try await peer(server, mode: mode)
            var readinessCount = 0
            server.onReady = { _ in readinessCount += 1 }
            try server.register(child.process, generation: 1)
            try child.proceed()
            _ = try await wait(child, phase: "rejected")
            XCTAssertEqual(readinessCount, 1, mode)
            server.shutdown()
        }
    }

    func testReplacementSurvivesStaleRetirementAndOldConnection() async throws {
        let server = try server()
        let old = try await peer(server, mode: "hello-pause")
        try server.register(old.process, generation: 1)
        try old.proceed()
        _ = try await wait(old, phase: "hello")
        let replacement = try await peer(server, generation: 2)
        try server.register(replacement.process, generation: 2)
        server.retire(old.process, generation: 1)
        var readiness: BackendControlServer.Readiness?
        server.onReady = { readiness = $0 }
        try old.proceed()
        _ = try await wait(old, phase: "rejected")
        try replacement.proceed()
        _ = try await wait(replacement, phase: "ready")
        XCTAssertTrue(readiness?.process === replacement.process)
        XCTAssertEqual(readiness?.generation, 2)
        XCTAssertThrowsError(try server.register(old.process, generation: 1))
    }

    func testRetirementAndDeadChildCannotProduceReadiness() async throws {
        let server = try server()
        let retired = try await peer(server, mode: "hello-pause")
        try server.register(retired.process, generation: 1)
        try retired.proceed()
        _ = try await wait(retired, phase: "hello")
        server.retire(retired.process, generation: 1)
        var ready = false
        server.onReady = { _ in ready = true }
        try retired.proceed()
        _ = try await wait(retired, phase: "rejected")
        XCTAssertFalse(ready)
        let dead = try await peer(server, generation: 2, mode: "hello-pause")
        try server.register(dead.process, generation: 2)
        try dead.proceed()
        _ = try await wait(dead, phase: "hello")
        dead.process.terminate()
        dead.process.waitUntilExit()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertThrowsError(try server.register(dead.process, generation: 3))
        XCTAssertFalse(ready)
    }

    func testStdoutCannotSupplyReadinessAndShutdownDoesNotSignalChild() async throws {
        let server = try server()
        let child = try await peer(server, mode: "stdout")
        var ready = false
        server.onReady = { _ in ready = true }
        try server.register(child.process, generation: 1)
        try child.proceed()
        _ = try await wait(child, phase: "stdout")
        XCTAssertFalse(ready)
        let clock = ContinuousClock()
        let start = clock.now
        server.shutdown()
        XCTAssertLessThan(start.duration(to: clock.now), .milliseconds(100))
        XCTAssertTrue(child.process.isRunning)
    }

    func testCleanupPreservesReplacementSocketPathAndDirectory() throws {
        let server = try server()
        let endpoint = server.endpoint!
        let directory = URL(fileURLWithPath: endpoint.path).deletingLastPathComponent().path
        XCTAssertEqual(unlink(endpoint.path), 0)
        XCTAssertTrue(FileManager.default.createFile(atPath: endpoint.path, contents: Data("replacement".utf8)))
        server.shutdown()
        XCTAssertEqual(try String(contentsOfFile: endpoint.path, encoding: .utf8), "replacement")
        try FileManager.default.removeItem(atPath: directory)
        let second = try self.server()
        let original = URL(fileURLWithPath: second.endpoint!.path).deletingLastPathComponent().path
        let moved = original + ".moved"
        XCTAssertEqual(rename(original, moved), 0)
        XCTAssertEqual(mkdir(original, 0o700), 0)
        second.shutdown()
        XCTAssertTrue(FileManager.default.fileExists(atPath: original))
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved + "/control"))
        try FileManager.default.removeItem(atPath: original)
        try FileManager.default.removeItem(atPath: moved)
    }
}
