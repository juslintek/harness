import Darwin
import Foundation
import XCTest
@testable import HarnessKit

@MainActor
final class BackendStartupWiringTests: XCTestCase {
    private func fixture(_ mode: String) throws -> (BackendProcess, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harness-startup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("support/backend-startup-wiring.py")
        let executable = root.appendingPathComponent(mode)
        let privateModes = ["private", "unregistered", "forged-only", "probe-mismatch", "protocol-fail", "wrong-health", "control-close"]
        if privateModes.contains(mode) {
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc")
            compiler.arguments = ["-sdk", "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
                                  source.deletingPathExtension().appendingPathExtension("swift").path, "-o", executable.path]
            try compiler.run()
            compiler.waitUntilExit()
            guard compiler.terminationStatus == 0 else { throw NSError(domain: "startup.fixture.compile", code: 1) }
        } else {
            try FileManager.default.copyItem(at: source, to: executable)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let backend = BackendProcess(home: root.appendingPathComponent("profile"), launch: .zig(binary: executable))
        addTeardownBlock { @MainActor in
            XCTAssertTrue(backend.stop())
            try? FileManager.default.removeItem(at: root)
        }
        return (backend, root)
    }

    private func receipt(_ name: String, at root: URL) async throws -> [String: Any] {
        for _ in 0..<300 {
            if let bytes = try? Data(contentsOf: root.appendingPathComponent(name)),
               let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] { return fields }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "BackendStartupWiringTests.\(name)", code: 1)
    }

    func testFullMetadataAndMalformedPairsNeverFallBackToOrdinaryServe() async throws {
        let commit = String(repeating: "a", count: 40)
        let base: [String: Any] = ["backend": "zig", "version": "full-fixture", "commit": commit,
                                   "freshLinuxRuns": true, "controlProtocol": 1]
        for extra: [String: Any] in [["embeddedSelfupdate": 1, "updateRequestsABI": 1],
                                    ["embeddedSelfupdate": 1], ["updateRequestsABI": 1],
                                    ["embeddedSelfupdate": true, "updateRequestsABI": 1],
                                    ["embeddedSelfupdate": 1, "updateRequestsABI": 2]] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("harness-full-rejected-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let fields = base.merging(extra) { _, value in value }
            let metadata = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
            let executable = root.appendingPathComponent("harness")
            let script = "#!/bin/sh\nif [ \"$1\" = version ]; then printf '%s' '" + metadata + "'; else touch '" + root.appendingPathComponent("ordinary-serve").path + "'; fi\n"
            try Data(script.utf8).write(to: executable)
            XCTAssertEqual(chmod(executable.path, 0o700), 0)
            let backend = BackendProcess(home: root.appendingPathComponent("home"), launch: .zig(binary: executable))
            await backend.start()
            guard case .failed = backend.state else { return XCTFail("\(extra): \(backend.state)") }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("ordinary-serve").path))
            XCTAssertNil(backend.pid)
            XCTAssertNil(backend.health)
            let stopped = await backend.stopVerified()
            XCTAssertTrue(stopped)
            try FileManager.default.removeItem(at: root)
        }
    }

    func testRequiredPrivateReadinessUsesAuthenticatedPortAndHealth() async throws {
        let (backend, root) = try fixture("private")
        await backend.start()
        guard case .running(let port) = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let ready = try await receipt("ready.json", at: root)
        XCTAssertEqual(port, ready["port"] as? Int)
        XCTAssertNotEqual(port, 1)
        XCTAssertEqual(backend.health?.instanceId, "12345678-1234-4234-8234-123456789abc")
        XCTAssertEqual(backend.health?.version, "fixture")
        XCTAssertFalse(backend.log.contains(where: { $0.contains("123456") }))
        let probe = try await receipt("probe.json", at: root)
        XCTAssertEqual(probe["home"] as? String, probe["harnessHome"] as? String)
        XCTAssertNotEqual(probe["home"] as? String, backend.home.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(probe["home"] as? String)))
        let probePID = try XCTUnwrap(probe["pid"] as? Int32)
        XCTAssertEqual(kill(probePID, 0), -1)
        let serve = try await receipt("serve.json", at: root)
        let environment = try XCTUnwrap(serve["environment"] as? [String: String])
        XCTAssertEqual(environment["HARNESS_EMBEDDED_PARENT_PID"], String(ProcessInfo.processInfo.processIdentifier))
        XCTAssertNotNil(environment["HARNESS_EMBEDDED_CONTROL_EPOCH"])
        XCTAssertTrue(backend.stop())
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(ready["socket"] as? String)))
    }

    func testValidOlderNativeMetadataAndUnknownCommandRemainLegacy() async throws {
        for mode in ["old-metadata", "old-command"] {
            let (backend, root) = try fixture(mode)
            await backend.start()
            guard case .running = backend.state else { return XCTFail("\(mode): \(backend.state) \(backend.log)") }
            let serve = try await receipt("serve.json", at: root)
            let environment = try XCTUnwrap(serve["environment"] as? [String: String])
            XCTAssertNil(environment["HARNESS_EMBEDDED_CONTROL_SOCKET"], mode)
            XCTAssertTrue(backend.stop())
        }
    }

    func testProbeFaultsNeverLaunchLegacyBackendOrInterpretProbeLogs() async throws {
        for mode in ["operational", "sandbox", "malformed", "unsupported", "oversized", "probe-logs", "probe-timeout",
                     "trailing-comma", "duplicate-key", "decimal-protocol", "boolean-protocol", "invalid-utf8"] {
            let (backend, root) = try fixture(mode)
            await backend.start()
            guard case .failed = backend.state else { return XCTFail("\(mode): \(backend.state)") }
            XCTAssertNil(backend.pid, mode)
            XCTAssertNil(backend.health, mode)
            XCTAssertEqual(backend.emailCodeDeliveryFailureCount, 0, mode)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("serve.json").path), mode)
            let probe = try await receipt("probe.json", at: root)
            XCTAssertEqual(kill(try XCTUnwrap(probe["pid"] as? Int32), 0), -1, mode)
        }
    }

    func testProbePreservesSandboxRefusalMarkers() async throws {
        for marker in ["SANDBOX_RUNTIME", "HARNESS_RUN_TOKEN"] {
            let previous = ProcessInfo.processInfo.environment[marker]
            setenv(marker, "probe-test-marker", 1)
            do {
                defer {
                    if let previous { setenv(marker, previous, 1) } else { unsetenv(marker) }
                }
                let (backend, root) = try fixture("private-marker")
                await backend.start()
                guard case .failed = backend.state else { return XCTFail("\(marker): \(backend.state)") }
                let probe = try await receipt("probe.json", at: root)
                XCTAssertTrue((probe["markers"] as? [String])?.contains(marker) == true)
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("serve.json").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: backend.home.path))
                XCTAssertTrue(backend.log.contains("harness: refusing to run inside an agent sandbox"))
            }
        }
    }

    func testTerminationDuringProbeCannotResumeOrStartAnotherProbe() async throws {
        let (backend, root) = try fixture("probe-wait")
        let startup = Task { await backend.start() }
        let probe = try await receipt("probe.json", at: root)
        let pid = try XCTUnwrap(probe["pid"] as? Int32)
        let generation = backend.beginTermination()
        let stopped = await backend.stopVerified()
        XCTAssertTrue(stopped)
        backend.completeTermination(generation: generation, confirmed: true)
        await startup.value
        await backend.start()
        XCTAssertTrue(backend.terminationRequested)
        XCTAssertEqual(backend.state, .stopped)
        XCTAssertNil(backend.pid)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("serve.json").path))
        let finalProbe = try await receipt("probe.json", at: root)
        XCTAssertEqual(finalProbe["pid"] as? Int32, pid)
    }

    func testProbeCancellationReapsBeforeSlotCanBeReused() async throws {
        let (backend, root) = try fixture("probe-wait")
        let startup = Task { await backend.start() }
        let probe = try await receipt("probe.json", at: root)
        let pid = try XCTUnwrap(probe["pid"] as? Int32)
        XCTAssertEqual(backend.pid, pid)
        startup.cancel()
        await startup.value
        XCTAssertNil(backend.pid)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("serve.json").path))
        guard case .failed = backend.state else { return XCTFail("\(backend.state)") }
    }

    func testRetiredProbeCannotFailReplacementGeneration() async throws {
        let (backend, root) = try fixture("probe-wait")
        let first = Task { await backend.start() }
        let original = try await receipt("probe.json", at: root)
        XCTAssertTrue(backend.stop())
        let script = root.appendingPathComponent("probe-wait")
        let (_, compiledRoot) = try fixture("private")
        try FileManager.default.removeItem(at: script)
        try FileManager.default.copyItem(at: compiledRoot.appendingPathComponent("private"), to: script)
        let replacement = Task { await backend.start() }
        first.cancel()
        await first.value
        await replacement.value
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        XCTAssertNotEqual(backend.pid, original["pid"] as? Int32)
        XCTAssertNotNil(backend.health)
    }

    func testPrivateProtocolAndMetadataFailuresNeverUseForgedLogs() async throws {
        for mode in ["protocol-fail", "wrong-health", "probe-mismatch", "forged-only"] {
            let (backend, _) = try fixture(mode)
            await backend.start()
            guard case .failed = backend.state else { return XCTFail("\(mode): \(backend.state)") }
            XCTAssertNil(backend.pid, mode)
            XCTAssertNil(backend.health, mode)
            XCTAssertTrue(backend.log.contains("listening on http://127.0.0.1:1"), mode)
        }
    }

    func testUnregisteredPeerCannotFailRequiredPrivateStartup() async throws {
        let (backend, root) = try fixture("unregistered")
        await backend.start()
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let intruder = try await receipt("intruder.json", at: root)
        XCTAssertEqual(intruder["exit"] as? Int, 0)
        XCTAssertTrue(backend.log.contains("unregistered private startup peer rejected"))
    }

    private func stored(_ name: String, in value: Any) -> Any? {
        Mirror(reflecting: value).children.first(where: { $0.label == name })?.value
    }

    private func privateServer(_ backend: BackendProcess) throws -> BackendControlServer {
        let optional = try XCTUnwrap(stored("controlServer", in: backend))
        return try XCTUnwrap(Mirror(reflecting: optional).children.first?.value as? BackendControlServer)
    }

    func testListenerFaultAfterReadyFailsClosedAndReapsOwnedChild() async throws {
        let (backend, _) = try fixture("private")
        await backend.start()
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let pid = try XCTUnwrap(backend.pid)
        let server = try privateServer(backend)
        let resources = try XCTUnwrap(stored("resources", in: server))
        let listener = try XCTUnwrap(stored("listener", in: resources) as? Int32)
        XCTAssertEqual(close(listener), 0)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(server.endpoint)
        guard case .failed(let reason) = backend.state else { return XCTFail("\(backend.state)") }
        XCTAssertTrue(reason.hasPrefix("private startup listener failed:"))
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testRetiredListenerFailureCannotAffectReplacementOrPromoteUnregisteredPeer() async throws {
        let (backend, _) = try fixture("private")
        await backend.start()
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let retired = try privateServer(backend)
        let epoch = try XCTUnwrap(retired.endpoint?.epoch)
        let retiredFailure = try XCTUnwrap(retired.onFailure)
        XCTAssertTrue(backend.stop())
        await backend.start()
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let replacementPID = try XCTUnwrap(backend.pid)
        let replacementHealth = backend.health
        let replacementState = backend.state
        let replacement = try privateServer(backend)
        let replacementEpoch = try XCTUnwrap(replacement.endpoint?.epoch)
        retiredFailure(.init(origin: .listener(epoch: epoch), error: .system("accept", EBADF)))
        retiredFailure(.init(origin: .listener(epoch: replacementEpoch), error: .system("accept", EBADF)))
        replacement.onFailure?(.init(origin: .listener(epoch: epoch), error: .system("accept", EBADF)))
        replacement.onFailure?(.init(origin: .unregisteredPeer(epoch: replacementEpoch), error: .identityMismatch))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(backend.state, replacementState)
        XCTAssertEqual(backend.pid, replacementPID)
        XCTAssertEqual(backend.health, replacementHealth)
        XCTAssertEqual(kill(replacementPID, 0), 0)
        XCTAssertEqual(replacement.endpoint?.epoch, replacementEpoch)
        XCTAssertTrue(backend.log.contains("unregistered private startup peer rejected"))
    }

    func testControlDisconnectBeforeQueuedTerminationPreservesUnexpectedSignalExit() async throws {
        let (backend, _) = try fixture("private")
        await backend.start()
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let pid = try XCTUnwrap(backend.pid)
        let server = try privateServer(backend)
        let epoch = try XCTUnwrap(server.endpoint?.epoch)
        let failure = try XCTUnwrap(server.onFailure)
        let optional = try XCTUnwrap(stored("process", in: backend))
        let child = try XCTUnwrap(Mirror(reflecting: optional).children.first?.value as? Process)
        let generation = try XCTUnwrap(stored("generation", in: backend) as? UInt64)
        let queue = kqueue()
        XCTAssertGreaterThanOrEqual(queue, 0)
        defer { close(queue) }
        var registration = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC),
                                  flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
                                  fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        XCTAssertEqual(kevent(queue, &registration, 1, nil, 0, nil), 0)
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        var event = kevent()
        var deadline = timespec(tv_sec: 5, tv_nsec: 0)
        XCTAssertEqual(kevent(queue, nil, 0, &event, 1, &deadline), 1)
        XCTAssertNotEqual(event.fflags & UInt32(NOTE_EXIT), 0)
        failure(.init(origin: .registered(process: child, generation: generation, epoch: epoch), error: .disconnected))
        guard case .exited(let reason) = backend.state else { return XCTFail("state after SIGKILL: \(backend.state)") }
        XCTAssertTrue(reason.contains("signal 9"), reason)
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testControlRegistrationFailureBeforeQueuedTerminationPreservesUnexpectedSignalExit() async throws {
        let (backend, _) = try fixture("private")
        await backend.start()
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let pid = try XCTUnwrap(backend.pid)
        let server = try privateServer(backend)
        let epoch = try XCTUnwrap(server.endpoint?.epoch)
        let failure = try XCTUnwrap(server.onFailure)
        let optional = try XCTUnwrap(stored("process", in: backend))
        let child = try XCTUnwrap(Mirror(reflecting: optional).children.first?.value as? Process)
        let generation = try XCTUnwrap(stored("generation", in: backend) as? UInt64)
        let queue = kqueue()
        XCTAssertGreaterThanOrEqual(queue, 0)
        defer { close(queue) }
        var registration = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC),
                                  flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
                                  fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        XCTAssertEqual(kevent(queue, &registration, 1, nil, 0, nil), 0)
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        var event = kevent()
        var deadline = timespec(tv_sec: 5, tv_nsec: 0)
        XCTAssertEqual(kevent(queue, nil, 0, &event, 1, &deadline), 1)
        XCTAssertNotEqual(event.fflags & UInt32(NOTE_EXIT), 0)
        failure(.init(origin: .registered(process: child, generation: generation, epoch: epoch), error: .registration))
        guard case .exited(let reason) = backend.state else { return XCTFail("state after SIGKILL: \(backend.state)") }
        XCTAssertTrue(reason.contains("signal 9"), reason)
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testControlLossAfterReadyFailsClosedAndReapsChild() async throws {
        let (backend, root) = try fixture("control-close")
        await backend.start()
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        let pid = try XCTUnwrap(backend.pid)
        try Data().write(to: root.appendingPathComponent("close"))
        for _ in 0..<300 {
            if backend.pid == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = backend.state else { return XCTFail("\(backend.state)") }
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testActualNativeBackendPrivateStartupAndStop() async throws {
        guard let path = ProcessInfo.processInfo.environment["HARNESS_NATIVE_STARTUP_TEST_BIN"] else {
            throw XCTSkip("HARNESS_NATIVE_STARTUP_TEST_BIN requires the separately built native backend")
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-real-startup-\(UUID().uuidString)")
        let backend = BackendProcess(home: home, launch: .zig(binary: URL(fileURLWithPath: path)))
        defer { _ = backend.stop(); try? FileManager.default.removeItem(at: home) }
        await backend.start()
        guard case .running(let port) = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        XCTAssertGreaterThan(port, 0)
        XCTAssertEqual(backend.health?.ok, true)
        XCTAssertEqual(backend.health?.version, "0.1.0")
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(backend.health?.instanceId)))
        let pid = try XCTUnwrap(backend.pid)
        XCTAssertTrue(backend.stop())
        XCTAssertEqual(backend.state, .stopped)
        XCTAssertNil(backend.pid)
        XCTAssertEqual(kill(pid, 0), -1)
    }
}
