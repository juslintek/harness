import Darwin
import Foundation
import HarnessSQLite
import XCTest
@testable import HarnessMac
@testable import HarnessKit

final class BackendUpdateOwnerTests: XCTestCase {
    private typealias Retained = BackendRetainedInstallation
    private typealias Wire = BackendUpdateWire

    @MainActor
    func testListenerFailureUsesFrozenEpochAfterEndpointShutdown() async throws {
        let fixture = try Fixture()
        try fixture.owner.start()
        try await fixture.wait { fixture.readiness.count == 1 }
        let originalEpoch = try XCTUnwrap(fixture.server.endpoint?.epoch)
        let resources = try XCTUnwrap(Mirror(reflecting: fixture.server).children.first { $0.label == "resources" }?.value)
        let listener = try XCTUnwrap(Mirror(reflecting: resources).children.first { $0.label == "listener" }?.value as? Int32)
        let retainedListener = dup(listener)
        let nonSocket = open("/dev/null", O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(retainedListener, 0)
        XCTAssertGreaterThanOrEqual(nonSocket, 0)
        defer { close(retainedListener); close(nonSocket) }
        XCTAssertEqual(dup2(nonSocket, listener), listener)
        try await fixture.wait(allowBlocked: true) { fixture.owner.state == .blocked }
        XCTAssertNil(fixture.server.endpoint)
        guard case let .system(operation, _) = fixture.blocked as? BackendControlServer.ControlError else {
            return XCTFail(fixture.diagnostics())
        }
        XCTAssertEqual(operation, "accept")
        XCTAssertEqual(fixture.readiness.count, 1)
        XCTAssertNotEqual(originalEpoch, "")
        try await fixture.finish()
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let home: URL
        let guardOwner: Retained.Guard
        let server = BackendControlServer()
        let owner: BackendUpdateOwner
        var readiness: [BackendControlServer.Readiness] = []
        var blocked: Error?
        let pin: Wire.Pin
        let secondPin: Wire.Pin

        init(failStandby: Bool = false, cancelFirst: Bool = false, secondUpdate: Bool = false, activationLoss: String? = nil, delayCoordinatorExit: Bool = false, groupAliveAfterCleaned: Bool = false, delayHealth: Bool = false, stopBarrier: Bool = false, verifyDrainOrdering: Bool = false) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("harness-owner-" + UUID().uuidString)
            home = root.appendingPathComponent("home")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let executable = root.appendingPathComponent("peer")
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            let peerSource = root.appendingPathComponent("peer-source.swift")
            let originalPeer = try String(contentsOf: package.appendingPathComponent("Tests/support/backend-update-owner-peer.swift"), encoding: .utf8)
            let probe = """
                if CommandLine.arguments == [CommandLine.arguments[0], "version", "--json"] {
                    let executable = URL(fileURLWithPath: CommandLine.arguments[0])
                    let directory = executable.deletingLastPathComponent()
                    let metadata = directory.lastPathComponent == "bin" ? directory.deletingLastPathComponent() : directory
                    do { FileHandle.standardOutput.write(try Data(contentsOf: metadata.appendingPathComponent("version.json"))) }
                    catch { exit(2) }
                    return
                }
            """
            let outputPeer = originalPeer.replacingOccurrences(of: "            let path = home.appendingPathComponent(\"peer-events\")", with: #"""
                        if text.hasPrefix("recv BIND") || text.hasPrefix("send DRAINED") {
                            FileHandle.standardOutput.write(Data("email code delivery failed\nlistening on http://127.0.0.1:1\nemail code for fixture: 123456\n".utf8))
                        }
                        if text.hasPrefix("recv RETIRED") {
                            for _ in 0..<80 { FileHandle.standardOutput.write(Data((String(repeating: "x", count: 4095) + "\n").utf8)) }
                            FileHandle.standardOutput.write(Data("email code delivery failed\nverified replacement output\n".utf8))
                        }
                        let path = home.appendingPathComponent("peer-events")
            """#)
            let stoppingPeer = outputPeer
                .replacingOccurrences(of: "    enum Failure: Error", with: "    nonisolated(unsafe) static var stopRequested = false\n    enum Failure: Error")
                .replacingOccurrences(of: "            home = URL(fileURLWithPath: environment[\"HARNESS_HOME\"]!)", with: #"""
                            home = URL(fileURLWithPath: environment["HARNESS_HOME"]!)
                            let options = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent("scenario.json"))) as! [String: Any]
                            if options["stopBarrier"] as? Bool == true {
                                signal(SIGTERM) { _ in BackendUpdateOwnerPeer.stopRequested = true }
                            }
                """#)
                .replacingOccurrences(of: "            while true {", with: #"""
                            while true {
                                if BackendUpdateOwnerPeer.stopRequested {
                                    try Data().write(to: home.appendingPathComponent("stop-waiting"))
                                    if FileManager.default.fileExists(atPath: home.appendingPathComponent("release-stop").path) { return }
                                }
                """#)
            let interruptedPeer = stoppingPeer.replacingOccurrences(of: "guard poll(&descriptors, nfds_t(descriptors.count), 10) >= 0 else { throw Failure.fixture(\"poll\") }", with: "if poll(&descriptors, nfds_t(descriptors.count), 10) < 0 { if errno == EINTR { continue }; throw Failure.fixture(\"poll\") }")
            try interruptedPeer.replacingOccurrences(of: "        signal(SIGPIPE, SIG_IGN)", with: probe + "\n        signal(SIGPIPE, SIG_IGN)")
                .write(to: peerSource, atomically: true, encoding: .utf8)
            compiler.arguments = ["swiftc", "-parse-as-library", "-swift-version", "6",
                                  peerSource.path,
                                  package.appendingPathComponent("Sources/HarnessKit/BackendUpdateWire.swift").path,
                                  package.appendingPathComponent("Sources/HarnessKit/BackendControl.swift").path,
                                  "-o", executable.path]
            let diagnostics = Pipe()
            compiler.standardError = diagnostics
            try compiler.run()
            let compilerDiagnostics = diagnostics.fileHandleForReading.readDataToEndOfFile()
            compiler.waitUntilExit()
            guard compiler.terminationStatus == 0 else {
                throw NSError(domain: "OwnerFixtureCompiler", code: Int(compiler.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(decoding: compilerDiagnostics, as: UTF8.self)])
            }
            guardOwner = try Retained.Guard.acquire(home: home)
            let previousResources = try Self.resources(root: root.appendingPathComponent("previous-resources"), executable: executable)
            let previousMetadata = try Self.metadata(version: "fixture-v1", commit: String(repeating: "a", count: 40))
            _ = try Retained.bootstrap(resources: previousResources, reference: "fixture-v1", capturedMetadata: previousMetadata,
                                       expectedMetadata: Retained.Metadata(captured: previousMetadata), guard: guardOwner)
            let candidateHome = root.appendingPathComponent("candidate-home")
            try FileManager.default.createDirectory(at: candidateHome, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let candidateMetadata = try Self.metadata(version: "fixture-v2", commit: String(repeating: "b", count: 40))
            let candidate = try Retained.bootstrap(resources: previousResources, home: candidateHome, reference: "fixture-v2", capturedMetadata: candidateMetadata,
                                                   expectedMetadata: Retained.Metadata(captured: candidateMetadata))
            try FileManager.default.copyItem(at: candidate.directory, to: home.appendingPathComponent("bin/fixture-v2"))
            pin = Wire.Pin(id: "fixture-update", repo: "/fixture/repository", branch: "fixture-branch", commitSha: String(repeating: "b", count: 40),
                           createdBy: "fixture-author", createdAt: 12, decidedBy: "fixture-reviewer", decidedAt: 13, flaggedPathsJson: "[ \"fixture-only\" ]")
            secondPin = Wire.Pin(id: "fixture-second", repo: "/fixture/repository", branch: "fixture-second", commitSha: String(repeating: "a", count: 40),
                                 createdBy: "fixture-author", createdAt: 14, decidedBy: nil, decidedAt: nil, flaggedPathsJson: "[]")
            let migration = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("code/src/server/db/migrations/034_selfupdate.sql")
            try Self.database(home: home, sql: String(contentsOf: migration, encoding: .utf8) + "\nPRAGMA user_version=34;")
            try Self.insert(home: home, pin: pin)
            try Self.insert(home: home, pin: secondPin)
            var scenario: [String: Any] = ["first": ["pin": try Self.object(pin), "candidateRef": "fixture-v2"], "failStandby": failStandby, "cancelFirst": cancelFirst]
            scenario["delayCoordinatorExit"] = delayCoordinatorExit
            scenario["groupAliveAfterCleaned"] = groupAliveAfterCleaned
            scenario["delayHealth"] = delayHealth
            scenario["stopBarrier"] = stopBarrier
            scenario["verifyDrainOrdering"] = verifyDrainOrdering
            if let activationLoss { scenario["activationLoss"] = activationLoss }
            if secondUpdate { scenario["second"] = ["pin": try Self.object(secondPin), "candidateRef": "fixture-v1"] }
            try JSONSerialization.data(withJSONObject: scenario).write(to: home.appendingPathComponent("scenario.json"))
            _ = try server.start()
            owner = try BackendUpdateOwner(server: server, guard: guardOwner, previous: Retained.pin(reference: "fixture-v1", guard: guardOwner),
                                           launch: BackendLaunch(executable: executable, arguments: [], directory: nil, environment: [:]))
            try previousMetadata.write(to: previousResources.appendingPathComponent("version.json"))
            owner.onReady = { [weak self] readiness, _ in self?.readiness.append(readiness) }
            owner.onBlocked = { [weak self] in self?.blocked = $0 }
            if verifyDrainOrdering {
                let written = server.onResponseWritten
                server.onResponseWritten = { [weak self] peer, response in
                    written?(peer, response)
                    guard response.op == .drainedACK || response.op == .cleanedACK else { return }
                    do { try self?.release("drain-begun-\(peer.generation)-\(response.op.rawValue)") }
                    catch { self?.blocked = error }
                }
                let received = server.onResponse
                server.onResponse = { [weak self] peer, response in
                    received?(peer, response)
                    guard response.op == .discarded else { return }
                    do { try self?.release("drain-begun-\(peer.generation)-\(response.op.rawValue)") }
                    catch { self?.blocked = error }
                }
            }
        }

        private static func metadata(version: String, commit: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["backend": "zig", "version": version, "commit": commit, "freshLinuxRuns": true,
                                                        "controlProtocol": 1, "embeddedSelfupdate": 1, "updateRequestsABI": 1])
        }

        private static func resources(root: URL, executable: URL) throws -> URL {
            for path in ["ui/assets", "adapters/.bin", "adapters/claude/bin", "adapters/codex/bin"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            }
            for name in ["harness", "harness-hook", "harness-mcp-stdio", "adapters/claude/bin/acp", "adapters/codex/bin/acp"] {
                let destination = root.appendingPathComponent(name)
                try FileManager.default.copyItem(at: executable, to: destination)
                guard chmod(destination.path, 0o755) == 0 else { throw POSIXError(.EACCES) }
            }
            try Data("<html>fixture</html>".utf8).write(to: root.appendingPathComponent("ui/index.html"))
            try Data("fixture".utf8).write(to: root.appendingPathComponent("ui/assets/app.js"))
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("adapters/.bin/claude-agent-acp").path, withDestinationPath: "../claude/bin/acp")
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("adapters/.bin/codex-acp").path, withDestinationPath: "../codex/bin/acp")
            return root
        }

        private static func object(_ pin: Wire.Pin) throws -> Any {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(pin))
        }

        private static func insert(home: URL, pin: Wire.Pin) throws {
            func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }
            let decidedBy = pin.decidedBy.map(quote) ?? "NULL"
            let decidedAt = pin.decidedAt.map(String.init) ?? "NULL"
            try database(home: home, sql: "INSERT INTO update_requests (id,repo,branch,commit_sha,status,flagged_paths,created_by,created_at,decided_by,decided_at) VALUES (\(quote(pin.id)),\(quote(pin.repo)),\(quote(pin.branch)),\(quote(pin.commitSha)),'verifying',\(quote(pin.flaggedPathsJson)),\(quote(pin.createdBy)),\(pin.createdAt),\(decidedBy),\(decidedAt))")
        }

        private static func database(home: URL, sql: String) throws {
            var database: OpaquePointer?
            guard sqlite3_open_v2(home.appendingPathComponent("harness.db").path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
                  let database else { throw POSIXError(.EIO) }
            defer { sqlite3_close(database) }
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw POSIXError(.EIO) }
            guard chmod(home.appendingPathComponent("harness.db").path, 0o600) == 0 else { throw POSIXError(.EACCES) }
        }

        func release(_ name: String) throws { try Data().write(to: home.appendingPathComponent(name)) }

        func events() -> String {
            (try? String(contentsOf: home.appendingPathComponent("peer-events"), encoding: .utf8)) ?? ""
        }

        func diagnostics() -> String {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
            let failures = names.filter { $0.hasPrefix("peer-failure-") }.compactMap { try? String(contentsOf: home.appendingPathComponent($0), encoding: .utf8) }
            return "state=\(owner.state.rawValue), blocked=\(String(describing: blocked))\n" + events() + failures.joined(separator: "\n")
        }

        func wait(allowBlocked: Bool = false, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while true {
                if condition() { return }
                if let blocked, !allowBlocked { throw NSError(domain: "OwnerFixtureBlocked", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(blocked)\n\(diagnostics())"]) }
                guard ContinuousClock.now < deadline else { throw NSError(domain: "OwnerFixtureTimeout", code: 1, userInfo: [NSLocalizedDescriptionKey: diagnostics()]) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func recordEvidence(_ name: String) throws {
            guard let directory = ProcessInfo.processInfo.environment["HARNESS_OWNER_FIXTURE_EVIDENCE_DIRECTORY"] else { return }
            let destination = URL(fileURLWithPath: directory).appendingPathComponent(name)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(diagnostics().utf8).write(to: destination.appendingPathComponent("peer-transcript.txt"))
            let facts: [String: Any] = ["state": owner.state.rawValue, "readyVersions": readiness.map(\.version),
                                        "readyGenerations": readiness.map(\.generation), "readyPids": readiness.map { $0.process.processIdentifier },
                                        "protocolOnly": true, "lockTransferProven": false, "sqliteBackupRestoreProven": false]
            try JSONSerialization.data(withJSONObject: facts, options: [.prettyPrinted, .sortedKeys]).write(to: destination.appendingPathComponent("facts.json"))
        }

        func finish() async throws {
            let stopped = await owner.stop()
            guard stopped else { throw NSError(domain: "OwnerFixtureCleanup", code: 1, userInfo: [NSLocalizedDescriptionKey: diagnostics() + " retained at " + root.path]) }
            try guardOwner.release()
            try FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    private func bootLocal(_ backend: BackendProcess) async throws -> AppModel {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(backend: backend, defaults: defaults)
        await model.useLocalServer(defaults: defaults)
        return model
    }

    @MainActor
    func testBackendProcessSelectsExistingCurrentAndPublishesVerifiedReplacement() async throws {
        let fixture = try Fixture()
        fixture.server.shutdown()
        try fixture.guardOwner.release()
        let bundled = fixture.root.appendingPathComponent("previous-resources/harness")
        let backend = BackendProcess(home: fixture.home, launch: .zig(binary: bundled))
        let model = try await bootLocal(backend)
        guard case .running(let port) = backend.state else {
            _ = await backend.stopVerified()
            return XCTFail("\(backend.state): \(backend.log), \(fixture.diagnostics())")
        }
        let previousPID = backend.pid
        let originalClient = try XCTUnwrap(model.client)
        let sessionGeneration = model.sessionGeneration
        XCTAssertFalse(backend.stop())
        XCTAssertEqual(backend.pid, previousPID)
        try fixture.release("go")
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while backend.health?.version != "fixture-v2" || !fixture.events().contains("retired") || backend.emailCodeDeliveryFailureCount != 1 {
            guard ContinuousClock.now < deadline else {
                _ = await backend.stopVerified()
                return XCTFail("\(backend.state): \(backend.log), \(fixture.diagnostics())")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(backend.state, .running(port: port))
        XCTAssertNotEqual(backend.pid, previousPID)
        XCTAssertEqual(backend.emailCodeDeliveryFailureCount, 1)
        XCTAssertTrue(backend.log.contains("verified replacement output"))
        XCTAssertFalse(backend.log.contains(where: { $0.contains("123456") }))
        XCTAssertFalse(model.isCurrent(originalClient, generation: sessionGeneration))
        XCTAssertEqual(model.sessionGeneration, sessionGeneration + 1)
        XCTAssertEqual(model.client?.origin, originalClient.origin)
        XCTAssertTrue(model.client === originalClient)
        XCTAssertEqual(backend.health?.instanceId, "00000000-0000-4000-8000-000000000001")
        let (remote, origin) = try await startBrowserDenialServer()
        defer { _ = remote.stop() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await model.connectRemote(origin: origin, defaults: defaults)
        XCTAssertEqual(model.client?.origin, origin)
        XCTAssertEqual(model.serverMode, .remote)
        XCTAssertEqual(backend.state, .stopped)
        try FileManager.default.removeItem(at: fixture.home.appendingPathComponent("go"))
        let reopened = BackendProcess(home: fixture.home, launch: .zig(binary: bundled))
        await reopened.start()
        XCTAssertEqual(reopened.health?.version, "fixture-v2", "\(reopened.state): \(reopened.log), \(fixture.diagnostics())")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appendingPathComponent("bin/current").path), "fixture-v2/bin/harness")
        let reopenedStopped = await reopened.stopVerified()
        XCTAssertTrue(reopenedStopped)
        try FileManager.default.removeItem(at: fixture.root)
    }

    @MainActor
    func testBackendProcessBootstrapsCompleteResourcesAndRejectsSelectedMetadataMismatch() async throws {
        let fixture = try Fixture()
        fixture.server.shutdown()
        try fixture.guardOwner.release()
        let fresh = fixture.root.appendingPathComponent("fresh")
        let binary = fixture.root.appendingPathComponent("previous-resources/harness")
        let backend = BackendProcess(home: fresh, launch: .zig(binary: binary))
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("{}".utf8).write(to: fresh.appendingPathComponent("scenario.json"))
        await backend.start()
        XCTAssertEqual(backend.health?.version, "fixture-v1", "\(backend.state): \(backend.log)")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fresh.appendingPathComponent("bin/current").path), "embedded-" + String(repeating: "a", count: 40) + "/bin/harness")
        let stopped = await backend.stopVerified()
        XCTAssertTrue(stopped)
        let sidecar = fresh.appendingPathComponent("bin/embedded-" + String(repeating: "a", count: 40) + "/version.json")
        let mismatched = try Self.probeMismatchExecutable(at: sidecar.deletingLastPathComponent().appendingPathComponent("bin/harness"))
        XCTAssertTrue(mismatched)
        await backend.start()
        guard case .failed = backend.state else { return XCTFail("\(backend.state)") }
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        let mismatchStopped = await backend.stopVerified()
        XCTAssertTrue(mismatchStopped)
        try FileManager.default.removeItem(at: fixture.root)
    }

    @MainActor
    func testBackendProcessCancellationAndNewOwnerRejectStaleHealth() async throws {
        let fixture = try Fixture(delayHealth: true)
        fixture.server.shutdown()
        try fixture.guardOwner.release()
        let backend = BackendProcess(home: fixture.home, launch: .zig(binary: fixture.root.appendingPathComponent("previous-resources/harness")))
        let startup = Task { await backend.start() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !fixture.events().contains("1 serve health-waiting") {
            guard ContinuousClock.now < deadline else { startup.cancel(); await startup.value; return XCTFail(fixture.diagnostics()) }
            try await Task.sleep(for: .milliseconds(5))
        }
        startup.cancel()
        await startup.value
        XCTAssertNil(backend.pid)
        XCTAssertNil(backend.health)
        guard case .failed = backend.state else { return XCTFail("\(backend.state)") }
        try Data().write(to: fixture.home.appendingPathComponent("peer-events"))
        let replacement = Task { await backend.start() }
        let replacementDeadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !fixture.events().contains("1 serve health-waiting") {
            guard ContinuousClock.now < replacementDeadline else { replacement.cancel(); await replacement.value; return XCTFail(fixture.diagnostics()) }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(backend.state, .starting)
        XCTAssertNil(backend.health)
        try fixture.release("release-health-1")
        await replacement.value
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        XCTAssertEqual(backend.health?.version, "fixture-v1")
        let stopped = await backend.stopVerified()
        XCTAssertTrue(stopped)
        try FileManager.default.removeItem(at: fixture.root)
    }

    @MainActor
    func testFailedOwnerShutdownBlocksRestartAndTerminationUntilCleanupIsProven() async throws {
        let fixture = try Fixture(groupAliveAfterCleaned: true)
        fixture.server.shutdown()
        try fixture.guardOwner.release()
        let backend = BackendProcess(home: fixture.home, launch: .zig(binary: fixture.root.appendingPathComponent("previous-resources/harness")))
        let model = try await bootLocal(backend)
        let originalClient = try XCTUnwrap(model.client)
        try fixture.release("go")
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while true {
            if case .failed = backend.state { break }
            guard ContinuousClock.now < deadline else { return XCTFail("\(backend.state): \(fixture.diagnostics())") }
            try await Task.sleep(for: .milliseconds(5))
        }
        let activeClient = try XCTUnwrap(model.client)
        XCTAssertTrue(activeClient === originalClient)
        let activeGeneration = model.sessionGeneration
        let activePID = backend.pid
        let (remote, origin) = try await startBrowserDenialServer()
        defer { _ = remote.stop() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        do {
            try await model.connectRemote(origin: origin, defaults: defaults)
            XCTFail("Unverified shutdown allowed a remote switch")
        } catch {
            XCTAssertNotNil(backend.shutdownWarning)
        }
        XCTAssertEqual(model.serverMode, .localManaged)
        XCTAssertNil(defaults.string(forKey: "harness.macos.server.mode"))
        XCTAssertNil(defaults.string(forKey: "harness.macos.remote.origin"))
        XCTAssertTrue(model.client === activeClient)
        XCTAssertEqual(model.sessionGeneration, activeGeneration)
        XCTAssertEqual(backend.pid, activePID)
        await model.restartBackend()
        XCTAssertTrue(model.client === activeClient)
        XCTAssertEqual(model.sessionGeneration, activeGeneration)
        XCTAssertEqual(backend.pid, activePID)
        XCTAssertNotNil(backend.shutdownWarning)
        let delegate = AppDelegate(model: model)
        var replies: [Bool] = []
        XCTAssertEqual(delegate.prepareToTerminate { replies.append($0) }, .terminateLater)
        XCTAssertEqual(delegate.prepareToTerminate { replies.append($0) }, .terminateLater)
        XCTAssertTrue(replies.isEmpty)
        let replyDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while replies.isEmpty {
            guard ContinuousClock.now < replyDeadline else { return XCTFail("termination did not reply") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(replies, [false])
        try fixture.release("release-group-helper")
        let helper = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.home.appendingPathComponent("group-helper.json"))) as? [String: Int32])
        let group = try XCTUnwrap(helper["group"])
        let groupDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while kill(-group, 0) != -1 || errno != ESRCH {
            guard ContinuousClock.now < groupDeadline else { return XCTFail("fixture process group remained alive") }
            try await Task.sleep(for: .milliseconds(5))
        }
        replies.removeAll()
        XCTAssertEqual(delegate.prepareToTerminate { confirmed in
            XCTAssertEqual(backend.state, .stopped)
            replies.append(confirmed)
        }, .terminateLater)
        let cleanDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while replies.isEmpty {
            guard ContinuousClock.now < cleanDeadline else { return XCTFail("clean termination did not reply") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(replies, [true])
        try FileManager.default.removeItem(at: fixture.root)
    }

    @MainActor
    func testConcurrentRestartCannotLaunchAfterAffirmativeTermination() async throws {
        let fixture = try Fixture(stopBarrier: true)
        fixture.server.shutdown()
        try fixture.guardOwner.release()
        let backend = BackendProcess(home: fixture.home, launch: .zig(binary: fixture.root.appendingPathComponent("previous-resources/harness")))
        let model = try await bootLocal(backend)
        guard case .running = backend.state else { return XCTFail("\(backend.state)") }
        let restart = Task { await model.restartBackend() }
        let barrierDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("stop-waiting").path) {
            guard ContinuousClock.now < barrierDeadline else { return XCTFail("native stop barrier was not reached") }
            try await Task.sleep(for: .milliseconds(5))
        }
        let delegate = AppDelegate(model: model)
        var replies: [Bool] = []
        XCTAssertEqual(delegate.prepareToTerminate { replies.append($0) }, .terminateLater)
        try fixture.release("release-stop")
        await restart.value
        let replyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while replies.isEmpty {
            guard ContinuousClock.now < replyDeadline else { return XCTFail("termination did not reply") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(backend.state, .stopped)
        XCTAssertNil(backend.pid)
        XCTAssertEqual(fixture.events().components(separatedBy: "serve send HELLO ").count - 1, 1)
        await backend.start()
        XCTAssertEqual(backend.state, .stopped)
        XCTAssertNil(backend.pid)
        _ = await backend.stopVerified()
        try FileManager.default.removeItem(at: fixture.root)
    }

    @MainActor
    func testDeniedConcurrentQuitFencesOldRestartAndAllowsLaterExplicitRestart() async throws {
        let fixture = try Fixture(stopBarrier: true)
        fixture.server.shutdown()
        try fixture.guardOwner.release()
        let backend = BackendProcess(home: fixture.home, launch: .zig(binary: fixture.root.appendingPathComponent("previous-resources/harness")))
        let model = try await bootLocal(backend)
        let originalClient = model.client
        let restart = Task { await model.restartBackend() }
        let barrierDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("stop-waiting").path) {
            guard ContinuousClock.now < barrierDeadline else { return XCTFail("native stop barrier was not reached") }
            try await Task.sleep(for: .milliseconds(5))
        }
        let delegate = AppDelegate(model: model)
        var replies: [Bool] = []
        XCTAssertEqual(delegate.prepareToTerminate { replies.append($0) }, .terminateLater)
        await restart.value
        let replyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while replies.isEmpty {
            guard ContinuousClock.now < replyDeadline else { return XCTFail("denied termination did not reply") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(replies, [false])
        XCTAssertTrue(model.client === originalClient)
        try fixture.release("release-stop")
        await model.restartBackend()
        guard case .running = backend.state else { return XCTFail("\(backend.state): \(backend.log)") }
        XCTAssertFalse(model.client === originalClient)
        XCTAssertEqual(fixture.events().components(separatedBy: "serve send HELLO ").count - 1, 2)
        let stopped = await backend.stopVerified()
        XCTAssertTrue(stopped)
        try FileManager.default.removeItem(at: fixture.root)
    }

    private static func probeMismatchExecutable(at executable: URL) throws -> Bool {
        let script = "#!/bin/sh\nprintf '%s' '{\"backend\":\"zig\",\"version\":\"different\",\"commit\":\"" + String(repeating: "a", count: 40) + "\",\"freshLinuxRuns\":true,\"controlProtocol\":1,\"embeddedSelfupdate\":1,\"updateRequestsABI\":1}'\n"
        try Data(script.utf8).write(to: executable)
        return chmod(executable.path, 0o755) == 0
    }

    @MainActor
    func testNativePeersCompleteUpdateAndCancelSecondUpdateOnSameActiveConnection() async throws {
        let fixture = try Fixture(secondUpdate: true, verifyDrainOrdering: true)
        do {
            try fixture.owner.start()
            try await fixture.wait { fixture.owner.state == .idle && fixture.readiness.count == 1 }
            XCTAssertEqual(fixture.readiness.first?.version, "fixture-v1")
            try fixture.release("go")
            try await fixture.wait { fixture.owner.state == .idle && fixture.events().contains("retired") }
            XCTAssertEqual(fixture.readiness.count, 2)
            XCTAssertEqual(fixture.readiness.last?.version, "fixture-v2")
            XCTAssertEqual(fixture.readiness.last?.generation, 3)
            XCTAssertNotEqual(fixture.readiness.first?.process.processIdentifier, fixture.readiness.last?.process.processIdentifier)
            let completed = try XCTUnwrap(BackendUpdateDatabase.read(home: fixture.home, id: fixture.pin.id))
            XCTAssertEqual(completed.pin, fixture.pin)
            XCTAssertEqual(completed.status, "done")
            XCTAssertEqual(completed.swappingAt, 123)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appendingPathComponent("bin/current").path), "fixture-v2/bin/harness")
            try fixture.release("go-second")
            try await fixture.wait { fixture.owner.state == .idle && fixture.events().contains("cancelled") }
            let cancelled = try XCTUnwrap(BackendUpdateDatabase.read(home: fixture.home, id: fixture.secondPin.id))
            XCTAssertEqual(cancelled.pin, fixture.secondPin)
            XCTAssertEqual(cancelled.status, "verifying")
            XCTAssertNil(cancelled.swappingAt)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.home.appendingPathComponent(".embedded-update").path), [])
            let health = try await APIClient(port: Int(try XCTUnwrap(fixture.readiness.last).port)).health()
            XCTAssertTrue(health.ok)
            XCTAssertEqual(health.version, "fixture-v2")
            XCTAssertNil(fixture.blocked)
            XCTAssertTrue(fixture.events().contains("3 standby send PREPARE 4"))
            XCTAssertTrue(fixture.events().contains("3 standby send CANCEL 5"))
            XCTAssertTrue(fixture.events().contains("1 serve drain-order-verified DRAINED_ACK"), fixture.diagnostics())
            XCTAssertTrue(fixture.events().contains("2 coordinator drain-order-verified CLEANED_ACK"), fixture.diagnostics())
            XCTAssertTrue(fixture.events().contains("4 coordinator drain-order-verified DISCARDED"), fixture.diagnostics())
            try fixture.recordEvidence("success-second-cancel")
            try await fixture.finish()
        } catch {
            let diagnostics = fixture.diagnostics()
            try? await fixture.finish()
            throw NSError(domain: "OwnerFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(error)\n\(diagnostics)"])
        }
    }

    @MainActor
    func testCooperativeStandbyFailureReturnsToPreviousThroughProtocolRestoreStub() async throws {
        let fixture = try Fixture(failStandby: true)
        do {
            try fixture.owner.start()
            try await fixture.wait { fixture.owner.state == .idle && fixture.readiness.count == 1 }
            try fixture.release("go")
            try await fixture.wait { fixture.owner.state == .idle && fixture.events().contains("retired") }
            let completed = try XCTUnwrap(BackendUpdateDatabase.read(home: fixture.home, id: fixture.pin.id))
            XCTAssertEqual(completed.pin, fixture.pin)
            XCTAssertEqual(completed.status, "rolled_back")
            XCTAssertEqual(completed.swappingAt, 123)
            XCTAssertEqual(fixture.readiness.count, 2)
            XCTAssertEqual(fixture.readiness.last?.version, "fixture-v1")
            XCTAssertTrue(fixture.events().contains("recv ABORT"))
            XCTAssertTrue(fixture.events().contains("send RESTORED"))
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appendingPathComponent("bin/current").path), "fixture-v1/bin/harness")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.home.appendingPathComponent(".embedded-update").path), [])
            XCTAssertNil(fixture.blocked)
            XCTAssertEqual(fixture.readiness.last?.generation, 4)
            try fixture.recordEvidence("cooperative-standby-failure")
            try await fixture.finish()
        } catch {
            let diagnostics = fixture.diagnostics()
            try? await fixture.finish()
            throw NSError(domain: "OwnerFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(error)\n\(diagnostics)"])
        }
    }

    @MainActor
    private func assertActivationLossBlocks(_ phase: String) async throws {
        let fixture = try Fixture(activationLoss: phase)
        do {
            try fixture.owner.start()
            try await fixture.wait { fixture.owner.state == .idle && fixture.readiness.count == 1 }
            try fixture.release("go")
            try await fixture.wait { fixture.owner.state == .blocked }
            let record = try XCTUnwrap(BackendUpdateDatabase.read(home: fixture.home, id: fixture.pin.id))
            XCTAssertEqual(record.pin, fixture.pin)
            XCTAssertEqual(record.status, "swapping")
            XCTAssertEqual(record.swappingAt, 123)
            XCTAssertEqual(fixture.readiness.count, 1)
            XCTAssertTrue(fixture.events().contains(phase == "beforeAck" ? "activation-ack-lost" : "activation-ready-lost"))
            XCTAssertFalse(fixture.events().contains("send RESTORED"))
            XCTAssertFalse(fixture.events().contains("recv COMPLETE"))
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appendingPathComponent("bin/current").path), "fixture-v2/bin/harness")
            try assertRetainedReceipt(fixture)
            try fixture.recordEvidence("activation-loss-" + phase)
            try await fixture.finish()
        } catch {
            let diagnostics = fixture.diagnostics()
            try? await fixture.finish()
            throw NSError(domain: "OwnerFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(error)\n\(diagnostics)"])
        }
    }

    @MainActor
    private func assertRetainedReceipt(_ fixture: Fixture) throws {
        let transactions = try FileManager.default.contentsOfDirectory(at: fixture.home.appendingPathComponent(".embedded-update"), includingPropertiesForKeys: nil)
        XCTAssertEqual(transactions.count, 1)
        let transaction = try XCTUnwrap(transactions.first)
        let receipt = transaction.appendingPathComponent("receipt.json")
        let facts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [String: Any])
        XCTAssertEqual(facts["phase"] as? String, "activationPossible")
    }

    @MainActor
    func testCandidateExitBeforeActivationAcknowledgementBlocksWithoutRollback() async throws {
        try await assertActivationLossBlocks("beforeAck")
    }

    @MainActor
    func testCandidateExitAfterActivationAcknowledgementBlocksWithoutRollback() async throws {
        try await assertActivationLossBlocks("afterAck")
    }

    @MainActor
    func testActiveDeathDuringCoordinatorExitRetainsReceipt() async throws {
        let fixture = try Fixture(delayCoordinatorExit: true)
        do {
            try fixture.owner.start()
            try await fixture.wait { fixture.owner.state == .idle && fixture.readiness.count == 1 }
            try fixture.release("go")
            try await fixture.wait { fixture.events().contains("cleaned-waiting") && fixture.owner.state == .awaitingCoordinatorExit }
            let active = try XCTUnwrap(fixture.readiness.last?.process)
            XCTAssertEqual(fixture.readiness.count, 2)
            XCTAssertTrue(active.isRunning)
            active.terminate()
            try await fixture.wait { fixture.owner.state == .blocked && !active.isRunning }
            try assertRetainedReceipt(fixture)
            try fixture.release("release-coordinator")
            let record = try XCTUnwrap(BackendUpdateDatabase.read(home: fixture.home, id: fixture.pin.id))
            XCTAssertEqual(record.pin, fixture.pin)
            XCTAssertEqual(record.status, "done")
            XCTAssertEqual(record.swappingAt, 123)
            XCTAssertFalse(fixture.events().contains("recv RETIRED"))
            XCTAssertFalse(fixture.events().contains("send RESTORED"))
            try fixture.recordEvidence("active-death-during-coordinator-exit")
            let stopped = await fixture.owner.stop()
            XCTAssertTrue(stopped, fixture.diagnostics())
            try assertRetainedReceipt(fixture)
            try await fixture.finish()
        } catch {
            let diagnostics = fixture.diagnostics()
            try? fixture.release("release-coordinator")
            try? await fixture.finish()
            throw NSError(domain: "OwnerFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(error)\n\(diagnostics)"])
        }
    }

    @MainActor
    func testStopRejectsReapedCoordinatorWithLiveGroupAndClosedOutput() async throws {
        let fixture = try Fixture(groupAliveAfterCleaned: true)
        do {
            try fixture.owner.start()
            try await fixture.wait { fixture.owner.state == .idle && fixture.readiness.count == 1 }
            try fixture.release("go")
            try await fixture.wait { fixture.owner.state == .blocked }
            let helperFacts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.home.appendingPathComponent("group-helper.json"))) as? [String: Int32])
            let helper = try XCTUnwrap(helperFacts["pid"])
            let group = try XCTUnwrap(helperFacts["group"])
            XCTAssertGreaterThan(helper, 1)
            XCTAssertGreaterThan(group, 1)
            XCTAssertEqual(getpgid(helper), group)
            XCTAssertEqual(kill(-group, 0), 0)
            let stoppedWithLiveGroup = await fixture.owner.stop()
            XCTAssertFalse(stoppedWithLiveGroup)
            XCTAssertEqual(fixture.owner.state, .blocked)
            try assertRetainedReceipt(fixture)
            try fixture.recordEvidence("reaped-coordinator-live-group")
            try fixture.release("release-group-helper")
            try await fixture.wait(allowBlocked: true) { errno = 0; return kill(-group, 0) == -1 && errno == ESRCH }
            try await fixture.finish()
        } catch {
            let diagnostics = fixture.diagnostics()
            try? fixture.release("release-group-helper")
            try? await fixture.finish()
            throw NSError(domain: "OwnerFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(error)\n\(diagnostics)"])
        }
    }

    @MainActor
    func testRestartWhileOldInitialHealthIsPendingRequiresNewGenerationHealth() async throws {
        let fixture = try Fixture(delayHealth: true)
        do {
            let oldEpoch = try XCTUnwrap(fixture.server.endpoint).epoch
            try fixture.owner.start()
            try await fixture.wait { fixture.events().contains("1 serve health-waiting") }
            XCTAssertEqual(fixture.owner.state, .starting)
            XCTAssertTrue(fixture.readiness.isEmpty)
            let stopped = await fixture.owner.stop()
            XCTAssertTrue(stopped, fixture.diagnostics())
            XCTAssertEqual(fixture.owner.state, .stopped)
            _ = try fixture.server.start()
            XCTAssertNotEqual(fixture.server.endpoint?.epoch, oldEpoch)
            try fixture.owner.start()
            try await fixture.wait { fixture.events().contains("2 serve health-waiting") }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(fixture.owner.state, .starting)
            XCTAssertTrue(fixture.readiness.isEmpty)
            XCTAssertNil(fixture.blocked)
            try fixture.release("release-health-2")
            try await fixture.wait { fixture.owner.state == .idle }
            XCTAssertEqual(fixture.readiness.count, 1)
            XCTAssertEqual(fixture.readiness.last?.generation, 2)
            XCTAssertEqual(fixture.readiness.last?.version, "fixture-v1")
            XCTAssertNil(fixture.blocked)
            try fixture.recordEvidence("restart-pending-initial-health")
            try await fixture.finish()
        } catch {
            let diagnostics = fixture.diagnostics()
            try? await fixture.finish()
            throw NSError(domain: "OwnerFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(error)\n\(diagnostics)"])
        }
    }
}
