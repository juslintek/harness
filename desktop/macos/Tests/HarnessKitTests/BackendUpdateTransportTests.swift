import Darwin
import Foundation
import XCTest
@testable import HarnessKit

@MainActor
final class BackendUpdateTransportTests: XCTestCase {
    private typealias Wire = BackendUpdateWire

    private final class Peer {
        let process: Process
        let input: Pipe
        let receipt: URL
        var sequence = 0

        init(process: Process, input: Pipe, receipt: URL) {
            self.process = process
            self.input = input
            self.receipt = receipt
        }
    }

    private func server(timeout: Duration = .seconds(2)) throws -> BackendControlServer {
        let server = BackendControlServer(timeout: timeout)
        _ = try server.start()
        addTeardownBlock { @MainActor in server.shutdown() }
        return server
    }

    private func peer(_ server: BackendControlServer, generation: UInt64, gated: Bool = true) async throws -> Peer {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("update-transport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let script = directory.appendingPathComponent("peer.py")
        try Self.script.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        let input = Pipe()
        let receipt = directory.appendingPathComponent("receipt.json")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, server.endpoint!.path, server.endpoint!.epoch, String(generation), gated ? "gated" : "ordinary", receipt.path]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        addTeardownBlock { @MainActor in
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: directory)
        }
        let peer = Peer(process: process, input: input, receipt: receipt)
        _ = try await wait(peer, sequence: 0)
        return peer
    }

    private func wait(_ peer: Peer, sequence: Int) async throws -> [String: Any] {
        for _ in 0..<500 {
            if let bytes = try? Data(contentsOf: peer.receipt),
               let receipt = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
               receipt["sequence"] as? Int == sequence { return receipt }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NSError(domain: "BackendUpdateTransportTests.wait", code: sequence)
    }

    private func until(_ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NSError(domain: "BackendUpdateTransportTests.until", code: 1)
    }

    private func instruct(_ peer: Peer, _ instruction: [String: Any]) throws -> Int {
        peer.sequence += 1
        var instruction = instruction
        instruction["sequence"] = peer.sequence
        var bytes = try JSONSerialization.data(withJSONObject: instruction)
        bytes.append(10)
        try peer.input.fileHandleForWriting.write(contentsOf: bytes)
        return peer.sequence
    }

    private func act(_ peer: Peer, _ instruction: [String: Any]) async throws -> [String: Any] {
        try await wait(peer, sequence: instruct(peer, instruction))
    }

    private func frame(_ envelope: Wire.Envelope) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Wire.encode(envelope)) as! [String: Any]
    }

    private func envelope(_ server: BackendControlServer, _ op: Wire.Operation, generation: UInt64,
                          seq: UInt64, tx: String = "", body: Wire.Body = .empty) -> Wire.Envelope {
        Wire.Envelope(op: op, epoch: server.endpoint!.epoch, tx: tx, generation: generation, seq: seq, body: body)
    }

    private func plan() throws -> Wire.Plan {
        struct Fixture: Decodable { let name: String; let json: String }
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("support/backend-update-wire-v1.json")
        let fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: path))
        let binding = try XCTUnwrap(fixtures.first { $0.name == "BIND" })
        guard case let .bind(body) = try Wire.decode(Data(binding.json.utf8)).body else { throw Wire.Violation.malformed }
        return body.plan
    }

    private func paddedPlan() throws -> Wire.Plan {
        let original = try plan()
        let pin = original.pin
        let paths = try JSONSerialization.data(withJSONObject: [String(repeating: "a", count: 4000), String(repeating: "b", count: 4000), String(repeating: "c", count: 4000)])
        let paddedPin = Wire.Pin(id: pin.id, repo: pin.repo, branch: pin.branch, commitSha: pin.commitSha,
                                 createdBy: pin.createdBy, createdAt: pin.createdAt, decidedBy: pin.decidedBy,
                                 decidedAt: pin.decidedAt, flaggedPathsJson: String(decoding: paths, as: UTF8.self))
        return Wire.Plan(pin: paddedPin, previous: original.previous, candidate: original.candidate,
                         homeId: original.homeId, instanceId: original.instanceId, port: original.port,
                         snapshotDirectoryId: original.snapshotDirectoryId, updateRequestsABI: 1)
    }

    func testConcurrentFixedRolesAndNegotiationAfterFullAcknowledgement() async throws {
        let server = try server()
        var negotiated: [UInt64] = []
        var ready: [UInt64] = []
        var written: [UInt64: [Wire.Operation]] = [:]
        server.onCapabilities = { peer, _ in negotiated.append(peer.generation) }
        server.onReady = { ready.append($0.generation) }
        server.onResponseWritten = { peer, response in written[peer.generation, default: []].append(response.op) }
        for (generation, role) in [(UInt64(1), Wire.Role.previous), (2, .coordinator), (3, .candidate)] {
            let child = try await peer(server, generation: generation, gated: role != .previous)
            try server.register(child.process, generation: generation, role: role, gated: role != .previous)
            XCTAssertThrowsError(try server.hello(process: child.process, generation: generation))
            let receipt = try await act(child, ["action": "startup"])
            XCTAssertEqual(receipt["phase"] as? String, "ready")
            XCTAssertEqual(try server.hello(process: child.process, generation: generation),
                           Wire.Hello(backend: "zig", version: "fixture", commit: nil, controlProtocol: 1))
            XCTAssertEqual((receipt["replies"] as? [[String: Any]])?.last?["op"] as? String, "UPDATE_CAPABILITIES_ACK")
            XCTAssertThrowsError(try server.register(child.process, generation: generation + 10, role: role, gated: true))
        }
        XCTAssertEqual(negotiated.sorted(), [1, 2, 3])
        XCTAssertEqual(ready, [1])
        XCTAssertEqual(written[1], [.helloACK, .activeReadyACK, .updateCapabilitiesACK])
        XCTAssertEqual(written[2], [.helloACK, .updateCapabilitiesACK])
        XCTAssertEqual(written[3], [.helloACK, .updateCapabilitiesACK])
    }

    func testCrossedCommandsPriorityAndCoalescedResponseThenCommand() async throws {
        let server = try server()
        let child = try await peer(server, generation: 1)
        try server.register(child.process, generation: 1, role: .coordinator, gated: true)
        _ = try await act(child, ["action": "startup"])
        let tx = String(repeating: "b", count: 32)
        var bound = false
        server.onResponse = { _, response in if response.op == .bound { bound = true } }
        _ = try server.send(.bind, body: .bind(Wire.Bind(role: .coordinator, plan: paddedPlan())), to: child.process, generation: 1, transaction: tx)
        _ = try await act(child, ["action": "reply", "op": "BOUND"])
        try await until { bound }
        var callbackError: Error?
        var commands: [Wire.Operation] = []
        var responses: [Wire.Operation] = []
        server.onResponse = { _, response in responses.append(response.op) }
        server.onCommand = { peer, command in
            do {
                commands.append(command.op)
                if command.op == .cleaned {
                    _ = try server.send(.discard, to: peer.process, generation: peer.generation)
                    try server.respond(.cleanedACK, to: command, process: peer.process, generation: peer.generation)
                } else {
                    try server.respond(.terminalAccepted, to: command, process: peer.process, generation: peer.generation)
                }
            } catch { callbackError = error }
        }
        let cleaned = envelope(server, .cleaned, generation: 1, seq: 3, tx: tx)
        let terminal = envelope(server, .terminalPropose, generation: 1, seq: 4, tx: tx, body: .terminal(Wire.Terminal(outcome: .done)))
        let receipt = try await act(child, ["action": "cross", "command": frame(cleaned), "next": frame(terminal)])
        XCTAssertNil(callbackError)
        XCTAssertEqual(receipt["order"] as? [String], ["CLEANED_ACK", "DISCARD", "TERMINAL_ACCEPTED"])
        XCTAssertEqual(commands, [.cleaned, .terminalPropose])
        XCTAssertEqual(responses, [.discarded])
    }

    func testOppositeResponseIsReadWhileAcknowledgementRemainsQueued() async throws {
        let server = try server()
        let child = try await peer(server, generation: 1)
        try server.register(child.process, generation: 1, role: .previous, gated: true)
        _ = try await act(child, ["action": "startup"])
        let plan = try plan()
        let tx = String(repeating: "f", count: 32)
        var bound = false
        server.onResponse = { _, response in if response.op == .bound { bound = true } }
        _ = try server.send(.bind, body: .bind(Wire.Bind(role: .previous, plan: plan)), to: child.process, generation: 1, transaction: tx)
        _ = try await act(child, ["action": "reply", "op": "BOUND"])
        try await until { bound }
        var order: [Wire.Operation] = []
        var callbackError: Error?
        server.onResponse = { _, response in order.append(response.op) }
        server.onResponseWritten = { _, response in if response.op == .commitACK { order.append(response.op) } }
        server.onCommand = { peer, command in
            do { try server.respond(.commitACK, to: command, process: peer.process, generation: peer.generation) }
            catch { callbackError = error }
        }
        let commit = envelope(server, .commit, generation: 1, seq: 3, tx: tx, body: .swapping(Wire.Swapping(swappingAt: 1)))
        _ = try server.send(.complete, body: .complete(Wire.Complete(pin: plan.pin, swappingAt: 1, outcome: .done)),
                            to: child.process, generation: 1)
        let receipt = try await act(child, ["action": "cross-response", "command": frame(commit)])
        XCTAssertNil(callbackError)
        XCTAssertEqual(receipt["phase"] as? String, "received")
        XCTAssertEqual(order, [.completeACK, .commitACK])
    }

    func testUnknownOwnerCommandFailsClosedWithoutDispatch() async throws {
        let server = try server()
        let child = try await peer(server, generation: 1, gated: false)
        try server.register(child.process, generation: 1, role: .previous)
        _ = try await act(child, ["action": "startup"])
        let prepare = envelope(server, .prepare, generation: 1, seq: 4,
                               body: .prepare(Wire.Prepare(pin: try plan().pin, candidateRef: "candidate")))
        var failure: BackendControlServer.Failure?
        server.onFailure = { failure = $0 }
        let receipt = try await act(child, ["action": "send", "frames": [frame(prepare)], "receive": 1])
        XCTAssertEqual(receipt["phase"] as? String, "rejected")
        XCTAssertEqual(failure?.error, .protocolViolation)
    }

    func testSiblingStaleGenerationAndDeadPeerRefused() async throws {
        let server = try server()
        let owned = try await peer(server, generation: 1)
        try server.register(owned.process, generation: 1, role: .candidate, gated: true)
        let sibling = try await peer(server, generation: 1)
        let refused = try await act(sibling, ["action": "startup"])
        XCTAssertEqual(refused["phase"] as? String, "rejected")
        _ = try await act(owned, ["action": "startup"])
        server.retire(owned.process, generation: 1)
        XCTAssertThrowsError(try server.send(.activate, to: owned.process, generation: 1))
        XCTAssertThrowsError(try server.register(owned.process, generation: 1, role: .candidate, gated: true))
        let replacement = try await peer(server, generation: 2)
        try server.register(replacement.process, generation: 2, role: .candidate, gated: true)
        server.retire(owned.process, generation: 1)
        _ = try await act(replacement, ["action": "startup"])
        replacement.process.terminate()
        replacement.process.waitUntilExit()
        XCTAssertThrowsError(try server.send(.activate, to: replacement.process, generation: 2))
        XCTAssertThrowsError(try server.register(replacement.process, generation: 3, role: .coordinator, gated: true))
    }

    func testStaleGenerationAndUnmatchedResponseCloseOwnedSession() async throws {
        for staleGeneration in [true, false] {
            let server = try server()
            let child = try await peer(server, generation: 2)
            try server.register(child.process, generation: 2, role: .candidate, gated: true)
            _ = try await act(child, ["action": "startup"])
            var failure: BackendControlServer.Failure?
            server.onFailure = { failure = $0 }
            let stale = envelope(server, .helloACK, generation: staleGeneration ? 1 : 2, seq: 1)
            let receipt = try await act(child, ["action": "send", "frames": [frame(stale)], "receive": 1])
            XCTAssertEqual(receipt["phase"] as? String, "rejected")
            guard case let .registered(process, generation, epoch) = failure?.origin else { return XCTFail() }
            XCTAssertTrue(process === child.process)
            XCTAssertEqual(generation, 2)
            XCTAssertEqual(epoch, server.endpoint!.epoch)
            XCTAssertEqual(failure?.error, .protocolViolation)
        }
    }

    func testPersistentIdlePartialFrameTimesOut() async throws {
        let server = try server(timeout: .milliseconds(150))
        let child = try await peer(server, generation: 1)
        try server.register(child.process, generation: 1, role: .candidate, gated: true)
        _ = try await act(child, ["action": "startup"])
        try await Task.sleep(for: .milliseconds(200))
        var failure: BackendControlServer.Failure?
        server.onFailure = { failure = $0 }
        let receipt = try await act(child, ["action": "partial"])
        XCTAssertEqual(receipt["phase"] as? String, "rejected")
        XCTAssertEqual(failure?.error, .timeout)
    }

    func testQueuedAckFencesNextCommandAndDoesNotBindEarly() async throws {
        let server = try server()
        let child = try await peer(server, generation: 1, gated: false)
        try server.register(child.process, generation: 1, role: .previous)
        _ = try await act(child, ["action": "startup"])
        let plan = try plan()
        let tx = String(repeating: "c", count: 32)
        var accepted = 0
        var written = 0
        var callbackError: Error?
        server.onResponseWritten = { _, response in if response.op == .prepared { written += 1 } }
        server.onCommand = { peer, command in
            accepted += 1
            do {
                try server.respond(.prepared, body: .reserved(Wire.Reserved(result: "reserved", transaction: tx, plan: plan)),
                                   to: command, process: peer.process, generation: peer.generation)
                XCTAssertThrowsError(try server.send(.quiesce, to: peer.process, generation: peer.generation))
            } catch { callbackError = error }
        }
        let prepare = envelope(server, .prepare, generation: 1, seq: 4,
                               body: .prepare(Wire.Prepare(pin: plan.pin, candidateRef: "candidate")))
        let cancel = envelope(server, .cancel, generation: 1, seq: 5, tx: tx)
        let receipt = try await act(child, ["action": "send", "frames": [frame(prepare), frame(cancel)], "receive": 1])
        XCTAssertEqual(receipt["phase"] as? String, "rejected")
        XCTAssertNil(callbackError)
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(written, 0)
    }

    func testPartiallyWrittenAcknowledgementStillFencesBinding() async throws {
        let server = try server()
        let child = try await peer(server, generation: 1, gated: false)
        try server.register(child.process, generation: 1, role: .previous)
        _ = try await act(child, ["action": "startup"])
        let original = try plan()
        let padded = try paddedPlan()
        let tx = String(repeating: "e", count: 32)
        var fullyWritten = false
        var callbackError: Error?
        server.onResponseWritten = { _, response in if response.op == .prepared { fullyWritten = true } }
        server.onCommand = { peer, command in
            do {
                try server.respond(.prepared, body: .reserved(Wire.Reserved(result: "reserved", transaction: tx, plan: padded)),
                                   to: command, process: peer.process, generation: peer.generation)
            } catch { callbackError = error }
        }
        let prepare = envelope(server, .prepare, generation: 1, seq: 4,
                               body: .prepare(Wire.Prepare(pin: original.pin, candidateRef: "candidate")))
        let premature = envelope(server, .cancel, generation: 1, seq: 5, tx: tx)
        let receipt = try await act(child, ["action": "partial-ack", "command": frame(prepare), "next": frame(premature)])
        XCTAssertNil(callbackError)
        XCTAssertEqual(receipt["phase"] as? String, "rejected")
        XCTAssertGreaterThan(receipt["receivedBytes"] as? Int ?? 0, 0)
        XCTAssertFalse(fullyWritten)
    }

    func testCancelAndRetirementPromoteCurrentRoleWithoutResettingCounters() async throws {
        let server = try server()
        let child = try await peer(server, generation: 1)
        try server.register(child.process, generation: 1, role: .candidate, gated: true)
        _ = try await act(child, ["action": "startup"])
        let plan = try plan()
        let tx = String(repeating: "d", count: 32)
        var bound = false
        server.onResponse = { _, response in if response.op == .bound { bound = true } }
        _ = try server.send(.bind, body: .bind(Wire.Bind(role: .candidate, plan: plan)), to: child.process, generation: 1, transaction: tx)
        _ = try await act(child, ["action": "reply", "op": "BOUND"])
        try await until { bound }
        _ = try server.send(.retired, to: child.process, generation: 1)
        let prepare = envelope(server, .prepare, generation: 1, seq: 3,
                               body: .prepare(Wire.Prepare(pin: plan.pin, candidateRef: "candidate")))
        var roles: [Wire.Role] = []
        var callbackError: Error?
        var reservations = 0
        server.onCommand = { peer, command in
            do {
                roles.append(peer.role)
                if command.op == .prepare {
                    reservations += 1
                    try server.respond(.prepared, body: .reserved(Wire.Reserved(result: "reserved", transaction: tx, plan: plan)),
                                       to: command, process: peer.process, generation: peer.generation)
                } else {
                    try server.respond(.cancelACK, to: command, process: peer.process, generation: peer.generation)
                }
            } catch { callbackError = error }
        }
        let receipt = try await act(child, ["action": "reply-next", "op": "RETIRED_ACK", "next": frame(prepare)])
        XCTAssertEqual(receipt["phase"] as? String, "received")
        let cancel = envelope(server, .cancel, generation: 1, seq: 4, tx: tx)
        _ = try await act(child, ["action": "send", "frames": [frame(cancel)], "receive": 1])
        let second = envelope(server, .prepare, generation: 1, seq: 5,
                              body: .prepare(Wire.Prepare(pin: plan.pin, candidateRef: "candidate")))
        _ = try await act(child, ["action": "send", "frames": [frame(second)], "receive": 1])
        XCTAssertNil(callbackError)
        XCTAssertEqual(roles, [.previous, .previous, .previous])
        XCTAssertEqual(reservations, 2)
    }

    private func boundPeer(_ server: BackendControlServer, role: Wire.Role) async throws -> (Peer, String) {
        let child = try await peer(server, generation: 1)
        try server.register(child.process, generation: 1, role: role, gated: true)
        _ = try await act(child, ["action": "startup"])
        let tx = String(repeating: "9", count: 32)
        var bound = false
        server.onResponse = { _, response in if response.op == .bound { bound = true } }
        _ = try server.send(.bind, body: .bind(Wire.Bind(role: role, plan: plan())), to: child.process, generation: 1, transaction: tx)
        _ = try await act(child, ["action": "reply", "op": "BOUND"])
        try await until { bound }
        server.onResponse = nil
        return (child, tx)
    }

    private func closingCommand(_ server: BackendControlServer, role: Wire.Role, tx: String) -> Wire.Envelope {
        if role == .coordinator { return envelope(server, .cleaned, generation: 1, seq: 3, tx: tx) }
        return envelope(server, .drained, generation: 1, seq: 3, tx: tx,
                        body: .transfer(Wire.Transfer(handoff: .previousToCoordinator)))
    }

    func testExpectedDrainedAndCleanedRequireFullAcknowledgementThenActualEOF() async throws {
        for role: Wire.Role in [.previous, .coordinator] {
            let server = try server()
            let (child, tx) = try await boundPeer(server, role: role)
            var drained: BackendControlServer.Peer?
            var failure: BackendControlServer.Failure?
            var callbackError: Error?
            var order: [String] = []
            server.onFailure = { failure = $0 }
            server.onDrained = { peer in drained = peer; order.append("eof") }
            server.onResponseWritten = { _, _ in order.append("ack") }
            server.onCommand = { peer, command in
                do {
                    try server.expectDrain(afterRespondingTo: command, process: peer.process, generation: peer.generation)
                    XCTAssertThrowsError(try server.participant(process: peer.process, generation: peer.generation))
                    XCTAssertThrowsError(try server.send(.discard, to: peer.process, generation: peer.generation))
                    try server.respond(role == .coordinator ? .cleanedACK : .drainedACK,
                                       to: command, process: peer.process, generation: peer.generation)
                } catch { callbackError = error }
            }
            let receipt = try await act(child, ["action": "drain-fragmented", "command": frame(closingCommand(server, role: role, tx: tx))])
            try await until { drained != nil || failure != nil }
            XCTAssertNil(callbackError)
            XCTAssertNil(failure)
            XCTAssertEqual(receipt["phase"] as? String, "drained")
            XCTAssertEqual(receipt["ack"] as? String, role == .coordinator ? "CLEANED_ACK" : "DRAINED_ACK")
            XCTAssertGreaterThan(receipt["ackBytes"] as? Int ?? 0, 4)
            XCTAssertEqual(order, ["ack", "eof"])
            XCTAssertTrue(drained?.process === child.process)
            XCTAssertEqual(drained?.generation, 1)
            XCTAssertEqual(drained?.role, role)
            XCTAssertEqual(drained?.epoch, server.endpoint!.epoch)
            XCTAssertTrue(child.process.isRunning)
            XCTAssertThrowsError(try server.participant(process: child.process, generation: 1))
            XCTAssertThrowsError(try server.hello(process: child.process, generation: 1))
            XCTAssertThrowsError(try server.send(.activate, to: child.process, generation: 1))
        }
    }

    func testDiscardedAcceptanceHalfClosesWithoutAdditionalWireOperation() async throws {
        let server = try server()
        let (child, _) = try await boundPeer(server, role: .coordinator)
        var drained = false
        var callbackError: Error?
        var failure: BackendControlServer.Failure?
        server.onDrained = { _ in drained = true }
        server.onFailure = { failure = $0 }
        server.onResponse = { peer, response in
            do { try server.expectDrain(after: response, process: peer.process, generation: peer.generation) }
            catch { callbackError = error }
        }
        _ = try server.send(.discard, to: child.process, generation: 1)
        let receipt = try await act(child, ["action": "discard-drain"])
        try await until { drained || failure != nil }
        XCTAssertEqual(receipt["phase"] as? String, "drained")
        XCTAssertNil(callbackError)
        XCTAssertNil(failure)
        XCTAssertTrue(drained)
    }

    func testReadOnlyDrainRejectsAnyAdditionalByteAndTimesOutWithoutEOF() async throws {
        for mode in ["drain-extra", "drain-hold"] {
            let server = try server(timeout: .milliseconds(200))
            let (child, tx) = try await boundPeer(server, role: .previous)
            var drained = false
            var failure: BackendControlServer.Failure?
            var callbackError: Error?
            server.onDrained = { _ in drained = true }
            server.onFailure = { failure = $0 }
            server.onCommand = { peer, command in
                do {
                    try server.expectDrain(afterRespondingTo: command, process: peer.process, generation: peer.generation)
                    try server.respond(.drainedACK, to: command, process: peer.process, generation: peer.generation)
                } catch { callbackError = error }
            }
            _ = try await act(child, ["action": mode, "command": frame(closingCommand(server, role: .previous, tx: tx))])
            try await until { failure != nil }
            XCTAssertNil(callbackError)
            XCTAssertFalse(drained)
            XCTAssertEqual(failure?.error, mode == "drain-extra" ? .protocolViolation : .timeout)
        }
    }

    func testDeadPeerEOFOnlyCleansTransportWithoutFreshAuthority() async throws {
        let server = try server()
        let (child, tx) = try await boundPeer(server, role: .previous)
        var drained: BackendControlServer.Peer?
        var failure: BackendControlServer.Failure?
        var callbackError: Error?
        server.onFailure = { failure = $0 }
        server.onDrained = { drained = $0 }
        server.onCommand = { peer, command in
            do {
                try server.expectDrain(afterRespondingTo: command, process: peer.process, generation: peer.generation)
                try server.respond(.drainedACK, to: command, process: peer.process, generation: peer.generation)
            } catch { callbackError = error }
        }
        server.onResponseWritten = { peer, response in
            guard response.op == .drainedACK else { return }
            child.process.terminate()
            child.process.waitUntilExit()
            do {
                XCTAssertThrowsError(try server.participant(process: peer.process, generation: peer.generation))
                XCTAssertThrowsError(try server.send(.activate, to: peer.process, generation: peer.generation))
            } catch { callbackError = error }
        }
        _ = try instruct(child, ["action": "drain-hold", "command": frame(closingCommand(server, role: .previous, tx: tx))])
        try await until { drained != nil || failure != nil }
        XCTAssertNil(callbackError)
        XCTAssertNil(failure)
        XCTAssertTrue(drained?.process === child.process)
        XCTAssertFalse(child.process.isRunning)
    }

    func testPeerMayExitImmediatelyAfterReceivingExpectedClosingAcknowledgement() async throws {
        let server = try server()
        let (child, tx) = try await boundPeer(server, role: .previous)
        var drained = false
        var failure: BackendControlServer.Failure?
        var callbackError: Error?
        server.onDrained = { _ in drained = true }
        server.onFailure = { failure = $0 }
        server.onCommand = { peer, command in
            do {
                try server.expectDrain(afterRespondingTo: command, process: peer.process, generation: peer.generation)
                try server.respond(.drainedACK, to: command, process: peer.process, generation: peer.generation)
            } catch { callbackError = error }
        }
        let receipt = try await act(child, ["action": "drain-exit", "command": frame(closingCommand(server, role: .previous, tx: tx))])
        try await until { drained || failure != nil }
        child.process.waitUntilExit()
        XCTAssertEqual(receipt["phase"] as? String, "exited")
        XCTAssertNil(callbackError)
        XCTAssertNil(failure)
        XCTAssertTrue(drained)
        XCTAssertFalse(child.process.isRunning)
    }

    func testUnexpectedEOFAndEOFBeforeClosingAcknowledgementRemainFailures() async throws {
        for expected in [false, true] {
            let server = try server()
            let (child, tx) = try await boundPeer(server, role: .previous)
            var failure: BackendControlServer.Failure?
            var drained = false
            var requested = false
            var callbackError: Error?
            server.onFailure = { failure = $0 }
            server.onDrained = { _ in drained = true }
            server.onCommand = { peer, command in
                do {
                    try server.expectDrain(afterRespondingTo: command, process: peer.process, generation: peer.generation)
                    requested = true
                } catch { callbackError = error }
            }
            if expected {
                _ = try await act(child, ["action": "send", "frames": [frame(closingCommand(server, role: .previous, tx: tx))], "receive": 0])
                try await until { requested || callbackError != nil }
            }
            _ = try await act(child, ["action": "close"])
            try await until { failure != nil }
            XCTAssertNil(callbackError)
            XCTAssertFalse(drained)
            XCTAssertEqual(failure?.error, .disconnected)
        }
    }

    func testDrainIntentRejectsUnrelatedCommandsAndUnacceptedResponses() async throws {
        let server = try server()
        let (child, tx) = try await boundPeer(server, role: .previous)
        let unmatched = envelope(server, .discarded, generation: 1, seq: 1, tx: tx)
        XCTAssertThrowsError(try server.expectDrain(after: unmatched, process: child.process, generation: 1))
        let unrelated = envelope(server, .cancel, generation: 1, seq: 3, tx: tx)
        var rejected = false
        var callbackError: Error?
        server.onCommand = { peer, command in
            do {
                XCTAssertThrowsError(try server.expectDrain(afterRespondingTo: command, process: peer.process, generation: peer.generation))
                rejected = true
            } catch { callbackError = error }
        }
        _ = try await act(child, ["action": "send", "frames": [frame(unrelated)], "receive": 0])
        try await until { rejected || callbackError != nil }
        XCTAssertNil(callbackError)
    }

    func testRegistrationQueryRequiresExactContextUntilExplicitRetirementAfterDeath() async throws {
        let server = try server()
        let child = try await peer(server, generation: 1)
        let sibling = try await peer(server, generation: 2)
        let epoch = server.endpoint!.epoch
        try server.register(child.process, generation: 1, role: .previous)
        XCTAssertTrue(server.isRegistered(process: child.process, generation: 1, epoch: epoch))
        XCTAssertFalse(server.isRegistered(process: child.process, generation: 2, epoch: epoch))
        XCTAssertFalse(server.isRegistered(process: child.process, generation: 1, epoch: String(repeating: "0", count: 32)))
        XCTAssertFalse(server.isRegistered(process: sibling.process, generation: 1, epoch: epoch))
        child.process.terminate()
        child.process.waitUntilExit()
        XCTAssertTrue(server.isRegistered(process: child.process, generation: 1, epoch: epoch))
        server.retire(child.process, generation: 1)
        XCTAssertFalse(server.isRegistered(process: child.process, generation: 1, epoch: epoch))
    }

    private static let script = #"""
import json, os, socket, struct, sys
path, epoch, generation, mode, receipt = sys.argv[1:]
generation = int(generation)
client = None

def record(sequence, **values):
    values['sequence'] = sequence
    with open(receipt + '.next', 'w') as stream:
        json.dump(values, stream)
    os.replace(receipt + '.next', receipt)

def envelope(op, seq, body):
    return dict(v=1, op=op, epoch=epoch, tx='', generation=generation, seq=seq, body=body)

def frame(message):
    payload = json.dumps(message, separators=(',', ':')).encode()
    return struct.pack('>I', len(payload)) + payload

def receive():
    def exact(count):
        output = b''
        while len(output) < count:
            chunk = client.recv(count - len(output))
            if not chunk:
                raise EOFError()
            output += chunk
        return output
    return json.loads(exact(struct.unpack('>I', exact(4))[0]))

def reply(command, op):
    return dict(command, op=op, body={})

record(0, phase='launched')
for line in sys.stdin:
    instruction = json.loads(line)
    sequence = instruction['sequence']
    try:
        action = instruction['action']
        if action == 'startup':
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.settimeout(3)
            client.connect(path)
            client.sendall(frame(envelope('HELLO', 1, dict(backend='zig', version='fixture', commit=None, controlProtocol=1))))
            replies = [receive()]
            seq = 2
            if mode == 'ordinary':
                client.sendall(frame(envelope('ACTIVE_READY', seq, dict(port=12345, instanceId='11111111-1111-1111-1111-111111111111', version='fixture', commit=None))))
                replies.append(receive())
                seq += 1
            client.sendall(frame(envelope('UPDATE_CAPABILITIES', seq, dict(embeddedSelfupdate=1, updateRequestsABI=1))))
            replies.append(receive())
            record(sequence, phase='ready', replies=replies)
        elif action == 'send':
            client.sendall(b''.join(frame(message) for message in instruction['frames']))
            replies = [receive() for _ in range(instruction['receive'])]
            record(sequence, phase='received', replies=replies)
        elif action in ('reply', 'reply-next'):
            command = receive()
            output = frame(reply(command, instruction['op']))
            if action == 'reply-next':
                output += frame(instruction['next'])
            client.sendall(output)
            if action == 'reply-next':
                receive()
            record(sequence, phase='received', command=command)
        elif action == 'cross':
            client.sendall(frame(instruction['command']))
            acknowledgement = receive()
            command = receive()
            client.sendall(frame(reply(command, 'DISCARDED')) + frame(instruction['next']))
            terminal = receive()
            record(sequence, phase='received', order=[acknowledgement['op'], command['op'], terminal['op']])
        elif action == 'cross-response':
            command = receive()
            client.sendall(frame(instruction['command']) + frame(dict(command, op='COMPLETE_ACK')))
            acknowledgement = receive()
            record(sequence, phase='received', acknowledgement=acknowledgement)
        elif action == 'partial-ack':
            client.sendall(frame(instruction['command']))
            first = client.recv(1)
            client.sendall(frame(instruction['next']))
            received = len(first)
            while True:
                chunk = client.recv(8192)
                if not chunk:
                    break
                received += len(chunk)
            record(sequence, phase='rejected', receivedBytes=received)
        elif action in ('drain-fragmented', 'drain-extra', 'drain-hold'):
            client.sendall(frame(instruction['command']))
            if action == 'drain-fragmented':
                header = b''.join(client.recv(1) for _ in range(4))
                length = struct.unpack('>I', header)[0]
                payload = b''
                while len(payload) < length:
                    chunk = client.recv(1)
                    if not chunk:
                        raise EOFError()
                    payload += chunk
                acknowledgement = json.loads(payload)
                ack_bytes = length + 4
            else:
                acknowledgement = receive()
                ack_bytes = len(frame(acknowledgement))
            receive_timeout = client.gettimeout()
            client.setblocking(False)
            try:
                unexpected = client.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT)
            except BlockingIOError:
                pass
            else:
                raise OSError('host closed or sent data before source EOF: ' + repr(unexpected))
            finally:
                client.settimeout(receive_timeout)
            if action == 'drain-extra':
                client.sendall(b'x')
                client.shutdown(socket.SHUT_WR)
            elif action == 'drain-fragmented':
                client.shutdown(socket.SHUT_WR)
            record(sequence, phase='drained', ack=acknowledgement['op'], ackBytes=ack_bytes)
        elif action == 'drain-exit':
            client.sendall(frame(instruction['command']))
            acknowledgement = receive()
            record(sequence, phase='exited', ack=acknowledgement['op'])
            os._exit(0)
        elif action == 'discard-drain':
            command = receive()
            client.sendall(frame(reply(command, 'DISCARDED')))
            client.shutdown(socket.SHUT_WR)
            if client.recv(1) != b'':
                raise OSError('unexpected wire operation after DISCARDED')
            record(sequence, phase='drained')
        elif action == 'close':
            client.shutdown(socket.SHUT_WR)
            record(sequence, phase='closed')
        elif action == 'partial':
            client.sendall(b'\x00\x00')
            receive()
            record(sequence, phase='unexpected')
    except (OSError, EOFError) as error:
        record(sequence, phase='rejected', error=str(error))
"""#
}
