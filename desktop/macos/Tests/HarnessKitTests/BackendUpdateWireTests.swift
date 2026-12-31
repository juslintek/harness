import Foundation
import XCTest
@testable import HarnessKit

final class BackendUpdateWireTests: XCTestCase {
    private typealias Wire = BackendUpdateWire
    private let epoch = String(repeating: "a", count: 32)
    private let transaction = String(repeating: "b", count: 32)

    private struct Fixture: Decodable {
        let name: String
        let valid: Bool
        let json: String
    }

    private func fixtures() throws -> [Fixture] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("support/backend-update-wire-v1.json")
        return try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: url))
    }

    private func fixture(_ name: String, tx: String? = nil, seq: UInt64 = 1) throws -> Wire.Envelope {
        let entry = try XCTUnwrap(try fixtures().first { $0.name == name })
        let decoded = try Wire.decode(Data(entry.json.utf8))
        return Wire.Envelope(op: decoded.op, epoch: decoded.epoch, tx: tx ?? decoded.tx,
                             generation: decoded.generation, seq: seq, body: decoded.body)
    }

    private func empty(_ op: Wire.Operation, tx: String = "", seq: UInt64) -> Wire.Envelope {
        Wire.Envelope(op: op, epoch: epoch, tx: tx, generation: 1, seq: seq, body: .empty)
    }

    private func response(_ op: Wire.Operation, to command: Wire.Envelope, body: Wire.Body = .empty) -> Wire.Envelope {
        Wire.Envelope(op: op, epoch: command.epoch, tx: command.tx, generation: command.generation,
                      seq: command.seq, body: body)
    }

    func testEveryOperationAndMalformedCorpus() throws {
        let entries = try fixtures()
        let valid = entries.filter(\.valid)
        XCTAssertEqual(Set(try valid.map { try Wire.decode(Data($0.json.utf8)).op }), Set(Wire.Operation.allCases))
        for entry in entries {
            if entry.valid {
                let decoded = try Wire.decode(Data(entry.json.utf8))
                XCTAssertEqual(try Wire.decode(Wire.encode(decoded)), decoded, entry.name)
            } else {
                XCTAssertThrowsError(try Wire.decode(Data(entry.json.utf8)), entry.name)
            }
        }
    }

    func testNestedUnknownFieldsAndEncodingValidation() throws {
        let valid = try fixture("PREPARED")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Wire.encode(valid)) as? [String: Any])
        var body = object["body"] as! [String: Any]
        var plan = body["plan"] as! [String: Any]
        var release = plan["candidate"] as! [String: Any]
        release["path"] = "/tmp/arbitrary"
        plan["candidate"] = release
        body["plan"] = plan
        object["body"] = body
        XCTAssertThrowsError(try Wire.decode(JSONSerialization.data(withJSONObject: object)))
        let mismatched = Wire.Envelope(op: .helloACK, epoch: epoch, tx: "", generation: 1, seq: 1,
                                      body: try fixture("HELLO").body)
        XCTAssertThrowsError(try Wire.encode(mismatched))
        XCTAssertThrowsError(try Wire.decode(Data([0xff])))
        XCTAssertThrowsError(try Wire.decode(Data(repeating: 32, count: Wire.maximumFrameBytes + 1)))
    }

    func testExactPinTextIsPreserved() throws {
        guard case let .prepare(payload) = try fixture("PREPARE").body else { return XCTFail() }
        XCTAssertEqual(payload.pin.flaggedPathsJson, "[ \"src/main.zig\" ]")
        guard case let .prepare(roundtrip) = try Wire.decode(Wire.encode(fixture("PREPARE"))).body else { return XCTFail() }
        XCTAssertEqual(roundtrip.pin, payload.pin)
    }

    func testCompleteAcknowledgementRejectsCanonicallyEquivalentPinText() throws {
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        try reserve(&session, seq: 1)
        guard case let .complete(payload) = try fixture("COMPLETE").body else { return XCTFail() }
        func completion(_ paths: String) -> Wire.Body {
            let pin = payload.pin
            return .complete(Wire.Complete(pin: Wire.Pin(
                id: pin.id, repo: pin.repo, branch: pin.branch, commitSha: pin.commitSha,
                createdBy: pin.createdBy, createdAt: pin.createdAt, decidedBy: pin.decidedBy,
                decidedAt: pin.decidedAt, flaggedPathsJson: paths),
                swappingAt: payload.swappingAt, outcome: payload.outcome))
        }
        let composed = "[\"caf\u{00e9}.zig\"]"
        let decomposed = "[\"cafe\u{0301}.zig\"]"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))
        let complete = Wire.Envelope(op: .complete, epoch: epoch, tx: transaction, generation: 1,
                                     seq: 1, body: completion(composed))
        try session.command(complete, from: .host)
        let changed = try Wire.decode(Wire.encode(response(.completeACK, to: complete, body: completion(decomposed))))
        XCTAssertThrowsError(try session.response(changed, from: .child))
        let exact = try Wire.decode(Wire.encode(response(.completeACK, to: complete, body: complete.body)))
        XCTAssertNoThrow(try session.response(exact, from: .child))
    }

    func testFragmentedTrickleAndCoalescedFrames() throws {
        let first = try fixture("HELLO")
        let second = try fixture("UPDATE_CAPABILITIES", seq: 2)
        let bytes = try Wire.frame(first) + Wire.frame(second)
        var decoder = Wire.StreamDecoder()
        var decoded: [Wire.Envelope] = []
        for byte in bytes {
            try decoder.append(Data([byte]))
            if let envelope = try decoder.next() { decoded.append(envelope) }
        }
        XCTAssertEqual(decoded, [first, second])
        XCTAssertTrue(decoder.buffered.isEmpty)
        try decoder.append(bytes)
        XCTAssertEqual(try decoder.next(), first)
        XCTAssertEqual(try decoder.next(), second)
        XCTAssertNil(try decoder.next())
    }

    func testInputBoundAndLengthPrefixes() throws {
        var decoder = Wire.StreamDecoder()
        let incomplete = Data([0, 2, 0, 0]) + Data(repeating: 32, count: Wire.maximumFrameBytes - 1)
        try decoder.append(incomplete)
        XCTAssertThrowsError(try decoder.append(Data(repeating: 0, count: Wire.maximumQueuedBytes)))
        XCTAssertLessThan(decoder.buffered.count, Wire.maximumQueuedBytes)
        for prefix: [UInt8] in [[0, 0, 0, 0], [0, 2, 0, 1], [255, 255, 255, 255]] {
            var invalid = Wire.StreamDecoder()
            XCTAssertThrowsError(try invalid.append(Data(prefix)))
        }
        let hello = try Wire.frame(fixture("HELLO"))
        for split in 0...hello.count {
            var fragmented = Wire.StreamDecoder()
            try fragmented.append(hello.prefix(split))
            if split < hello.count { XCTAssertNil(try fragmented.next()) }
            try fragmented.append(hello.dropFirst(split))
            XCTAssertEqual(try fragmented.next(), try fixture("HELLO"))
        }
    }

    func testMaximumFrameAndOutputCap() throws {
        let source = try Wire.encode(fixture("HELLO"))
        var padded = source
        padded.append(Data(repeating: 32, count: Wire.maximumFrameBytes - source.count))
        XCTAssertEqual(try Wire.decode(padded), try fixture("HELLO"))
        var decoder = Wire.StreamDecoder()
        try decoder.append(Data([0, 2, 0, 0]) + padded + Data([0, 2, 0, 0]) + padded)
        XCTAssertEqual(try decoder.next(), try fixture("HELLO"))
        XCTAssertEqual(try decoder.next(), try fixture("HELLO"))
        var outbox = Wire.Outbox()
        let command = try fixture("HELLO")
        let size = try Wire.frame(command).count
        for _ in 0..<(Wire.maximumQueuedBytes / size) { try outbox.enqueue(command) }
        XCTAssertThrowsError(try outbox.enqueue(command))
        XCTAssertLessThanOrEqual(outbox.queuedBytes, Wire.maximumQueuedBytes)
        XCTAssertThrowsError(try outbox.didWrite(Wire.maximumQueuedBytes))
    }

    func testAcknowledgementPriorityWithoutInterleavingPartialFrames() throws {
        var outbox = Wire.Outbox()
        let command = try fixture("HELLO")
        let acknowledgement = response(.helloACK, to: command)
        try outbox.enqueue(command)
        try outbox.enqueue(acknowledgement)
        XCTAssertEqual(outbox.bytes(maximum: Wire.maximumQueuedBytes), try Wire.frame(acknowledgement))
        try outbox.didWrite(1)
        try outbox.enqueue(acknowledgement)
        XCTAssertEqual(outbox.bytes(maximum: Wire.maximumQueuedBytes), try Wire.frame(acknowledgement).dropFirst())
        try outbox.didWrite(Wire.frame(acknowledgement).count - 1)
        XCTAssertEqual(outbox.bytes(maximum: Wire.maximumQueuedBytes), try Wire.frame(acknowledgement))
        try outbox.didWrite(Wire.frame(acknowledgement).count)
        XCTAssertEqual(outbox.bytes(maximum: Wire.maximumQueuedBytes), try Wire.frame(command))
    }

    func testAcknowledgementPreemptsSelectedCommandUntilFirstByteIsWritten() throws {
        let command = try fixture("HELLO")
        let acknowledgement = response(.helloACK, to: command)
        for reportZeroWrite in [false, true] {
            var outbox = Wire.Outbox()
            try outbox.enqueue(command)
            XCTAssertEqual(outbox.bytes(maximum: 8), try Wire.frame(command).prefix(8))
            if reportZeroWrite { try outbox.didWrite(0) }
            try outbox.enqueue(acknowledgement)
            XCTAssertEqual(outbox.bytes(maximum: Wire.maximumQueuedBytes), try Wire.frame(acknowledgement))
            try outbox.didWrite(Wire.frame(acknowledgement).count)
            XCTAssertEqual(outbox.bytes(maximum: Wire.maximumQueuedBytes), try Wire.frame(command))
            try outbox.didWrite(Wire.frame(command).count)
            XCTAssertEqual(outbox.queuedBytes, 0)
        }
        var partial = Wire.Outbox()
        try partial.enqueue(command)
        _ = partial.bytes(maximum: 1)
        try partial.didWrite(1)
        try partial.enqueue(acknowledgement)
        XCTAssertEqual(partial.bytes(maximum: Wire.maximumQueuedBytes), try Wire.frame(command).dropFirst())
        try partial.didWrite(Wire.frame(command).count - 1)
        XCTAssertEqual(partial.bytes(maximum: Wire.maximumQueuedBytes), try Wire.frame(acknowledgement))
    }

    func testStartupRejectsActiveReadyBeforeHelloAndLateHello() throws {
        var premature = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        XCTAssertThrowsError(try premature.command(fixture("ACTIVE_READY", tx: "", seq: 1), from: .child))
        XCTAssertEqual(premature.nextChild, 1)
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        let hello = try fixture("HELLO")
        try session.command(hello, from: .child)
        try session.response(response(.helloACK, to: hello), from: .host)
        XCTAssertThrowsError(try session.command(fixture("HELLO", seq: 2), from: .child))
        let ready = try fixture("ACTIVE_READY", tx: "", seq: 2)
        try session.command(ready, from: .child)
        try session.response(response(.activeReadyACK, to: ready), from: .host)
        XCTAssertThrowsError(try session.command(fixture("ACTIVE_READY", tx: "", seq: 3), from: .child))
        let capabilities = try fixture("UPDATE_CAPABILITIES", seq: 3)
        try session.command(capabilities, from: .child)
        try session.response(response(.updateCapabilitiesACK, to: capabilities), from: .host)
        XCTAssertEqual(session.nextChild, 4)
    }

    func testGatedStartupKeepsBoundActiveReadyOnContiguousCounter() throws {
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .candidate)
        let hello = try fixture("HELLO")
        try session.command(hello, from: .child)
        try session.response(response(.helloACK, to: hello), from: .host)
        let capabilities = try fixture("UPDATE_CAPABILITIES", seq: 2)
        try session.command(capabilities, from: .child)
        try session.response(response(.updateCapabilitiesACK, to: capabilities), from: .host)
        guard case let .bind(binding) = try fixture("BIND").body else { return XCTFail() }
        let bind = Wire.Envelope(op: .bind, epoch: epoch, tx: transaction, generation: 1, seq: 1,
                                 body: .bind(Wire.Bind(role: .candidate, plan: binding.plan)))
        try session.command(bind, from: .host)
        try session.response(response(.bound, to: bind), from: .child)
        let ready = try fixture("ACTIVE_READY", tx: transaction, seq: 3)
        try session.command(ready, from: .child)
        try session.response(response(.activeReadyACK, to: ready), from: .host)
        XCTAssertEqual(session.nextChild, 4)
        XCTAssertEqual(session.nextHost, 2)
    }

    func testIndependentCountersAndMatchingResponseSet() throws {
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        let hello = try fixture("HELLO")
        try session.command(hello, from: .child)
        XCTAssertThrowsError(try session.command(hello, from: .child))
        XCTAssertThrowsError(try session.response(response(.commitACK, to: hello), from: .host))
        try session.response(response(.helloACK, to: hello), from: .host)
        XCTAssertEqual(session.nextChild, 2)
        XCTAssertEqual(session.nextHost, 1)
        XCTAssertThrowsError(try session.command(hello, from: .child))
        try reserve(&session, seq: 2)
        let host = empty(.quiesce, tx: transaction, seq: 1)
        let child = try fixture("COMMIT", seq: 3)
        try session.command(host, from: .host)
        try session.command(child, from: .child)
        try session.response(response(.commitACK, to: child), from: .host)
        try session.response(response(.quiesced, to: host), from: .child)
        XCTAssertEqual(session.nextChild, 4)
        XCTAssertEqual(session.nextHost, 2)
        XCTAssertThrowsError(try session.response(response(.quiesced, to: host), from: .child))
    }

    private func reserve(_ session: inout Wire.Session, seq: UInt64, tx: String? = nil) throws {
        let prepare = try fixture("PREPARE", seq: seq)
        try session.command(prepare, from: .child)
        var body = try fixture("PREPARED").body
        if let tx, case let .reserved(reserved) = body {
            body = .reserved(Wire.Reserved(result: "reserved", transaction: tx, plan: reserved.plan))
        }
        try session.response(response(.prepared, to: prepare, body: body), from: .host)
    }

    func testPrepareRejectionNeverBindsAndWrongEchoRejected() throws {
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        let prepare = try fixture("PREPARE")
        try session.command(prepare, from: .child)
        let rejected = try fixture("PREPARED_REJECTED").body
        let reply = response(.prepared, to: prepare, body: rejected)
        let wrong = Wire.Envelope(op: reply.op, epoch: reply.epoch, tx: transaction, generation: 1, seq: 1, body: rejected)
        XCTAssertThrowsError(try session.response(wrong, from: .host))
        try session.response(reply, from: .host)
        XCTAssertEqual(session.tx, "")
        try reserve(&session, seq: 2)
        XCTAssertEqual(session.tx, transaction)
        XCTAssertThrowsError(try session.command(empty(.cancel, seq: 3), from: .child))
    }

    func testRetirementAcknowledgementUnbindsBeforeCoalescedNextPrepare() throws {
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .candidate)
        let bind = try fixture("BIND")
        guard case let .bind(binding) = bind.body else { return XCTFail() }
        let candidateBind = Wire.Envelope(op: .bind, epoch: epoch, tx: transaction, generation: 1, seq: 1,
                                         body: .bind(Wire.Bind(role: .candidate, plan: binding.plan)))
        try session.command(candidateBind, from: .host)
        try session.response(response(.bound, to: candidateBind), from: .child)
        XCTAssertEqual(session.tx, transaction)
        let retirement = empty(.retired, tx: transaction, seq: 2)
        try session.command(retirement, from: .host)
        let acknowledgement = response(.retiredACK, to: retirement)
        var decoder = Wire.StreamDecoder()
        let nextTransaction = String(repeating: "d", count: 32)
        let prepare = try fixture("PREPARE")
        try decoder.append(Wire.frame(acknowledgement) + Wire.frame(prepare))
        try session.response(XCTUnwrap(decoder.next()), from: .child)
        XCTAssertEqual(session.role, .previous)
        XCTAssertEqual(session.tx, "")
        try session.command(XCTUnwrap(decoder.next()), from: .child)
        guard case let .reserved(reserved) = try fixture("PREPARED").body else { return XCTFail() }
        try session.response(response(.prepared, to: prepare, body: .reserved(Wire.Reserved(
            result: "reserved", transaction: nextTransaction, plan: reserved.plan))), from: .host)
        XCTAssertEqual(session.tx, nextTransaction)
        XCTAssertEqual(session.generation, 1)
        XCTAssertEqual(session.epoch, epoch)
        XCTAssertEqual(session.nextHost, 3)
        XCTAssertEqual(session.nextChild, 2)
        XCTAssertThrowsError(try session.command(empty(.cancel, tx: transaction, seq: 2), from: .child))
    }

    func testCancellationUnbindsOnlyAfterAckIsFullyWrittenAndSupportsSecondUpdate() throws {
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        try reserve(&session, seq: 1)
        let cancel = empty(.cancel, tx: transaction, seq: 2)
        try session.command(cancel, from: .child)
        try session.response(response(.cancelACK, to: cancel), from: .host, fullyWritten: false)
        XCTAssertEqual(session.tx, transaction)
        XCTAssertThrowsError(try session.command(fixture("PREPARE", seq: 3), from: .child))
        try session.responseWritten()
        XCTAssertEqual(session.tx, "")
        try reserve(&session, seq: 3, tx: String(repeating: "d", count: 32))
        XCTAssertEqual(session.nextChild, 4)
        XCTAssertEqual(session.nextHost, 1)
        XCTAssertEqual(session.generation, 1)
        XCTAssertThrowsError(try session.responseWritten())
    }

    func testBindRejectsRoleMismatchAndUnbindingRejectsOtherOutstandingCommand() throws {
        var coordinator = try Wire.Session(epoch: epoch, generation: 1, role: .candidate)
        XCTAssertThrowsError(try coordinator.command(fixture("BIND"), from: .host))
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        try reserve(&session, seq: 1)
        let cancel = empty(.cancel, tx: transaction, seq: 2)
        let host = empty(.quiesce, tx: transaction, seq: 1)
        try session.command(cancel, from: .child)
        try session.command(host, from: .host)
        XCTAssertThrowsError(try session.response(response(.cancelACK, to: cancel), from: .host))
        try session.response(response(.quiesced, to: host), from: .child)
        try session.response(response(.cancelACK, to: cancel), from: .host)
    }

    func testPartialDeadlineCannotBeExtendedByTrickleBytes() throws {
        let start = ContinuousClock.now
        var decoder = Wire.StreamDecoder(partialTimeout: .seconds(3))
        let bytes = try Wire.frame(fixture("HELLO"))
        try decoder.append(bytes.prefix(1), at: start)
        try decoder.append(bytes.dropFirst().prefix(1), at: start.advanced(by: .seconds(2)))
        XCTAssertThrowsError(try decoder.append(bytes.dropFirst(2), at: start.advanced(by: .seconds(3))))
        XCTAssertThrowsError(try decoder.checkDeadline(at: start.advanced(by: .seconds(3))))
        var complete = Wire.StreamDecoder(partialTimeout: .seconds(3))
        try complete.append(bytes, at: start)
        XCTAssertNoThrow(try complete.checkDeadline(at: start.advanced(by: .seconds(10))))
        XCTAssertEqual(try complete.next(at: start.advanced(by: .seconds(10))), try fixture("HELLO"))
        var coalesced = Wire.StreamDecoder(partialTimeout: .seconds(3))
        try coalesced.append(bytes + bytes.prefix(1), at: start)
        XCTAssertThrowsError(try coalesced.append(bytes.dropFirst(), at: start.advanced(by: .seconds(3))))
        var secondPartial = Wire.StreamDecoder(partialTimeout: .seconds(3))
        try secondPartial.append(bytes, at: start)
        try secondPartial.append(bytes.prefix(1), at: start.advanced(by: .seconds(10)))
        XCTAssertNoThrow(try secondPartial.checkDeadline(at: start.advanced(by: .seconds(12))))
        XCTAssertThrowsError(try secondPartial.checkDeadline(at: start.advanced(by: .seconds(13))))
    }

    func testOppositeResponseIsDemultiplexedWhileAckWriteIsPartial() throws {
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        try reserve(&session, seq: 1)
        let host = empty(.quiesce, tx: transaction, seq: 1)
        let child = try fixture("COMMIT", seq: 2)
        try session.command(host, from: .host)
        try session.command(child, from: .child)
        try session.response(response(.quiesced, to: host), from: .child, fullyWritten: false)
        try session.response(response(.commitACK, to: child), from: .host)
        try session.responseWritten()
        let next = empty(.retired, tx: transaction, seq: 2)
        try session.command(next, from: .host)
        try session.response(response(.retiredACK, to: next), from: .child)
        XCTAssertEqual(session.tx, "")
        XCTAssertEqual(session.nextHost, 3)
        XCTAssertEqual(session.nextChild, 3)
    }

    func testHandoffAndCompleteResponsesEchoExactData() throws {
        var session = try Wire.Session(epoch: epoch, generation: 1, role: .previous)
        try reserve(&session, seq: 1)
        let transfer = try fixture("LOCK_TRANSFER")
        try session.command(transfer, from: .host)
        let wrong = Wire.Body.transfer(Wire.Transfer(handoff: .candidateToCoordinator))
        XCTAssertThrowsError(try session.response(response(.published, to: transfer, body: wrong), from: .child))
        try session.response(response(.published, to: transfer, body: try fixture("PUBLISHED").body), from: .child)
        let complete = try fixture("COMPLETE", seq: 2)
        try session.command(complete, from: .host)
        guard case let .complete(payload) = complete.body else { return XCTFail() }
        let altered = Wire.Body.complete(Wire.Complete(pin: payload.pin, swappingAt: payload.swappingAt + 1, outcome: payload.outcome))
        XCTAssertThrowsError(try session.response(response(.completeACK, to: complete, body: altered), from: .child))
        try session.response(response(.completeACK, to: complete, body: complete.body), from: .child)
    }
}
