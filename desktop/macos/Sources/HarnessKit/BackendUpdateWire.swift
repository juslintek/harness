import CoreFoundation
import Foundation

enum BackendUpdateWire {
    static let maximumFrameBytes = 131_072
    static let maximumQueuedBytes = 2 * (maximumFrameBytes + 4)
    static let maximumInteger: UInt64 = 9_007_199_254_740_991

    enum Violation: Error, Equatable {
        case malformed, limit, correlation, sequence, binding, timeout
    }

    enum Role: String, Codable, Equatable { case previous, coordinator, candidate }
    enum Outcome: String, Codable, Equatable { case done, rolledBack = "rolled_back" }
    enum Handoff: String, Codable, Equatable {
        case previousToCoordinator = "previous_to_coordinator"
        case coordinatorToCandidate = "coordinator_to_candidate"
        case candidateToCoordinator = "candidate_to_coordinator"
        case coordinatorToPrevious = "coordinator_to_previous"
    }
    struct FsID: Codable, Equatable { let device: String; let inode: String }
    struct Participant: Codable, Equatable {
        let role: Role
        let generation: UInt64
        let pid: UInt32
        let uid: UInt32
        let auditToken: [UInt32]
        let birthSeconds: String
        let birthMicroseconds: UInt64
    }
    struct Release: Codable, Equatable {
        let ref: String
        let version: String
        let commit: String
        let directoryId: FsID
    }
    struct Pin: Codable, Equatable {
        let id: String
        let repo: String
        let branch: String
        let commitSha: String
        let createdBy: String
        let createdAt: UInt64
        let decidedBy: String?
        let decidedAt: UInt64?
        let flaggedPathsJson: String

        static func == (lhs: Pin, rhs: Pin) -> Bool {
            lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.repo.utf8.elementsEqual(rhs.repo.utf8)
                && lhs.branch.utf8.elementsEqual(rhs.branch.utf8) && lhs.commitSha.utf8.elementsEqual(rhs.commitSha.utf8)
                && lhs.createdBy.utf8.elementsEqual(rhs.createdBy.utf8) && lhs.createdAt == rhs.createdAt
                && lhs.decidedBy.map { Data($0.utf8) } == rhs.decidedBy.map { Data($0.utf8) }
                && lhs.decidedAt == rhs.decidedAt && lhs.flaggedPathsJson.utf8.elementsEqual(rhs.flaggedPathsJson.utf8)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(repo, forKey: .repo)
            try container.encode(branch, forKey: .branch)
            try container.encode(commitSha, forKey: .commitSha)
            try container.encode(createdBy, forKey: .createdBy)
            try container.encode(createdAt, forKey: .createdAt)
            try container.encode(decidedBy, forKey: .decidedBy)
            try container.encode(decidedAt, forKey: .decidedAt)
            try container.encode(flaggedPathsJson, forKey: .flaggedPathsJson)
        }
    }
    struct Plan: Codable, Equatable {
        let pin: Pin
        let previous: Release
        let candidate: Release
        let homeId: FsID
        let instanceId: String
        let port: UInt16
        let snapshotDirectoryId: FsID
        let updateRequestsABI: UInt64
    }
    struct GrantFacts: Codable, Equatable {
        let handoff: Handoff
        let source: Participant
        let recipient: Participant
        let homeId: FsID
    }
    struct Hello: Codable, Equatable {
        let backend: String
        let version: String
        let commit: String?
        let controlProtocol: UInt64
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(backend, forKey: .backend)
            try container.encode(version, forKey: .version)
            try container.encode(commit, forKey: .commit)
            try container.encode(controlProtocol, forKey: .controlProtocol)
        }
    }
    struct ActiveReady: Codable, Equatable {
        let port: UInt16
        let instanceId: String
        let version: String
        let commit: String?
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(port, forKey: .port)
            try container.encode(instanceId, forKey: .instanceId)
            try container.encode(version, forKey: .version)
            try container.encode(commit, forKey: .commit)
        }
    }
    struct Capabilities: Codable, Equatable { let embeddedSelfupdate: UInt64; let updateRequestsABI: UInt64 }
    struct Prepare: Codable, Equatable { let pin: Pin; let candidateRef: String }
    struct Reserved: Codable, Equatable { let result: String; let transaction: String; let plan: Plan }
    enum Rejection: String, Codable { case busy, ineligible, resources, controlABI = "control_abi" }
    struct Rejected: Codable, Equatable { let result: String; let reason: Rejection }
    struct Bind: Codable, Equatable { let role: Role; let plan: Plan }
    struct Swapping: Codable, Equatable { let swappingAt: UInt64 }
    struct Transfer: Codable, Equatable { let handoff: Handoff }
    struct OldReaped: Codable, Equatable { let generation: UInt64; let swappingAt: UInt64 }
    struct SnapshotReady: Codable, Equatable { let snapshotId: FsID; let schemaVersion: UInt64; let updateRequestsABI: UInt64 }
    struct Launch: Codable, Equatable { let role: Role }
    struct Spawned: Codable, Equatable { let child: Participant }
    struct StandbyReady: Codable, Equatable {
        let instanceId: String
        let version: String
        let commit: String
        let schemaVersion: UInt64
        let updateRequestsABI: UInt64
    }
    enum StandbyFailure: String, Codable { case migration, controlABI = "control_abi", instance, home, resources }
    struct StandbyFailed: Codable, Equatable { let reason: StandbyFailure }
    struct Generation: Codable, Equatable { let generation: UInt64 }
    struct Restored: Codable, Equatable { let schemaVersion: UInt64; let updateRequestsABI: UInt64 }
    struct ActiveConfirmed: Codable, Equatable { let child: Participant; let outcome: Outcome }
    struct Terminal: Codable, Equatable { let outcome: Outcome }
    struct Complete: Codable, Equatable { let pin: Pin; let swappingAt: UInt64; let outcome: Outcome }

    enum Body: Equatable {
        case empty, hello(Hello), activeReady(ActiveReady), capabilities(Capabilities), prepare(Prepare)
        case reserved(Reserved), rejected(Rejected), bind(Bind), swapping(Swapping), grantFacts(GrantFacts)
        case transfer(Transfer), oldReaped(OldReaped), snapshotReady(SnapshotReady), launch(Launch), spawned(Spawned)
        case standbyReady(StandbyReady), standbyFailed(StandbyFailed), generation(Generation), restored(Restored)
        case activeConfirmed(ActiveConfirmed), terminal(Terminal), complete(Complete)
    }

    enum Direction: Equatable { case host, child
        var opposite: Direction { self == .host ? .child : .host }
    }
    enum Operation: String, CaseIterable, Codable {
        case hello = "HELLO"
        case activeReady = "ACTIVE_READY"
        case updateCapabilities = "UPDATE_CAPABILITIES"
        case prepare = "PREPARE"
        case bind = "BIND"
        case coordinatorReady = "COORDINATOR_READY"
        case commit = "COMMIT"
        case cancel = "CANCEL"
        case discard = "DISCARD"
        case quiesce = "QUIESCE"
        case lockTransfer = "LOCK_TRANSFER"
        case lockGranted = "LOCK_GRANTED"
        case lockConfirmed = "LOCK_CONFIRMED"
        case drained = "DRAINED"
        case oldReaped = "OLD_REAPED"
        case launch = "LAUNCH"
        case standbyPrepare = "STANDBY_PREPARE"
        case abort = "ABORT"
        case candidateReaped = "CANDIDATE_REAPED"
        case activate = "ACTIVATE"
        case activeConfirmed = "ACTIVE_CONFIRMED"
        case terminalPropose = "TERMINAL_PROPOSE"
        case complete = "COMPLETE"
        case cleaned = "CLEANED"
        case retired = "RETIRED"
        case helloACK = "HELLO_ACK"
        case activeReadyACK = "ACTIVE_READY_ACK"
        case updateCapabilitiesACK = "UPDATE_CAPABILITIES_ACK"
        case prepared = "PREPARED"
        case bound = "BOUND"
        case coordinatorReadyACK = "COORDINATOR_READY_ACK"
        case commitACK = "COMMIT_ACK"
        case cancelACK = "CANCEL_ACK"
        case discarded = "DISCARDED"
        case quiesced = "QUIESCED"
        case published = "PUBLISHED"
        case adopted = "ADOPTED"
        case lockConfirmedACK = "LOCK_CONFIRMED_ACK"
        case drainedACK = "DRAINED_ACK"
        case snapshotReady = "SNAPSHOT_READY"
        case spawned = "SPAWNED"
        case standbyReady = "STANDBY_READY"
        case standbyFailed = "STANDBY_FAILED"
        case restored = "RESTORED"
        case activateACK = "ACTIVATE_ACK"
        case activeConfirmedACK = "ACTIVE_CONFIRMED_ACK"
        case terminalAccepted = "TERMINAL_ACCEPTED"
        case completeACK = "COMPLETE_ACK"
        case cleanedACK = "CLEANED_ACK"
        case retiredACK = "RETIRED_ACK"

        var direction: Direction? {
            switch self {
            case .bind, .discard, .quiesce, .lockTransfer, .lockGranted, .lockConfirmed, .oldReaped, .standbyPrepare, .abort, .candidateReaped, .activate, .activeConfirmed, .complete, .retired: return .host
            case .hello, .activeReady, .updateCapabilities, .prepare, .coordinatorReady, .commit, .cancel, .drained, .launch, .terminalPropose, .cleaned: return .child
            default: return nil
            }
        }
        var responses: Set<Operation> {
            switch self {
            case .hello: return [.helloACK]
            case .activeReady: return [.activeReadyACK]
            case .updateCapabilities: return [.updateCapabilitiesACK]
            case .prepare: return [.prepared]
            case .bind: return [.bound]
            case .coordinatorReady: return [.coordinatorReadyACK]
            case .commit: return [.commitACK]
            case .cancel: return [.cancelACK]
            case .discard: return [.discarded]
            case .quiesce: return [.quiesced]
            case .lockTransfer: return [.published]
            case .lockGranted: return [.adopted]
            case .lockConfirmed: return [.lockConfirmedACK]
            case .drained: return [.drainedACK]
            case .oldReaped: return [.snapshotReady]
            case .launch: return [.spawned]
            case .standbyPrepare: return [.standbyReady, .standbyFailed]
            case .abort: return [.quiesced]
            case .candidateReaped: return [.restored]
            case .activate: return [.activateACK]
            case .activeConfirmed: return [.activeConfirmedACK]
            case .terminalPropose: return [.terminalAccepted]
            case .complete: return [.completeACK]
            case .cleaned: return [.cleanedACK]
            case .retired: return [.retiredACK]
            default: return []
            }
        }
    }
    struct Envelope: Equatable {
        let op: Operation
        let epoch: String
        let tx: String
        let generation: UInt64
        let seq: UInt64
        let body: Body
    }

    fileprivate indirect enum Rule: Sendable {
        case object([String: Rule]), array(Rule, Int, Int), text(Int, Int), integer(UInt64, UInt64)
        case oneOf([String]), optional(Rule), oid, uuid, version, ref, decU64, pin, anyText

        func check(_ value: Any) throws {
            switch self {
            case let .object(fields):
                guard let object = value as? [String: Any], Set(object.keys) == Set(fields.keys) else { throw Violation.malformed }
                for (key, rule) in fields { try rule.check(object[key]!) }
            case let .array(rule, minimum, maximum):
                guard let elements = value as? [Any], (minimum...maximum).contains(elements.count) else { throw Violation.malformed }
                for element in elements { try rule.check(element) }
            case let .text(minimum, maximum):
                guard let text = value as? String, (minimum...maximum).contains(text.utf8.count), !text.utf8.contains(0) else { throw Violation.malformed }
            case .anyText:
                guard let text = value as? String, !text.utf8.contains(0) else { throw Violation.malformed }
            case let .integer(minimum, maximum):
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue >= Double(minimum), number.doubleValue <= Double(maximum),
                      number.doubleValue.rounded(.towardZero) == number.doubleValue else { throw Violation.malformed }
            case let .oneOf(values):
                guard let text = value as? String, values.contains(text) else { throw Violation.malformed }
            case let .optional(rule):
                if !(value is NSNull) { try rule.check(value) }
            case .oid:
                guard let text = value as? String, [40, 64].contains(text.utf8.count), hex(text) else { throw Violation.malformed }
            case .uuid:
                guard let text = value as? String, text.utf8.count == 36,
                      UUID(uuidString: text)?.uuidString.lowercased() == text else { throw Violation.malformed }
            case .version:
                guard let text = value as? String, !text.isEmpty, text.unicodeScalars.count <= 128,
                      !text.utf8.contains(0) else { throw Violation.malformed }
            case .ref:
                guard let text = value as? String, !["current", ".", ".."].contains(text),
                      (1...128).contains(text.utf8.count), let first = text.utf8.first,
                      asciiAlphaNumeric(first), text.utf8.allSatisfy({ asciiAlphaNumeric($0) || [46, 95, 45].contains($0) }) else { throw Violation.malformed }
            case .decU64:
                guard let text = value as? String, !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
                      text == "0" || text.first != "0", UInt64(text) != nil else { throw Violation.malformed }
            case .pin:
                try Self.pinFields.check(value)
                let pin = value as! [String: Any]
                guard (pin["decidedBy"] is NSNull) == (pin["decidedAt"] is NSNull),
                      let encoded = (pin["flaggedPathsJson"] as? String)?.data(using: .utf8),
                      let paths = try JSONSerialization.jsonObject(with: encoded) as? [Any] else { throw Violation.malformed }
                try Rule.array(.text(0, 4096), 0, 256).check(paths)
            }
        }
        static var pinFields: Rule { .object([
            "id": .text(1, 128), "repo": .text(1, 4096), "branch": .text(1, 1024), "commitSha": .oid,
            "createdBy": .text(1, 128), "createdAt": uint0, "decidedBy": .optional(.text(1, 128)),
            "decidedAt": .optional(uint0), "flaggedPathsJson": .text(0, 32768)
        ]) }
    }
    private static let uint0 = Rule.integer(0, maximumInteger)
    private static let u53 = Rule.integer(1, maximumInteger)
    private static let one = Rule.integer(1, 1)
    private static let roles = Rule.oneOf(["previous", "coordinator", "candidate"])
    private static let outcome = Rule.oneOf(["done", "rolled_back"])
    private static let handoff = Rule.oneOf(["previous_to_coordinator", "coordinator_to_candidate", "candidate_to_coordinator", "coordinator_to_previous"])
    private static let fsID = Rule.object(["device": .decU64, "inode": .decU64])
    private static let participant = Rule.object([
        "role": roles, "generation": u53, "pid": .integer(2, 2147483647), "uid": .integer(0, 4294967295),
        "auditToken": .array(.integer(0, 4294967295), 8, 8), "birthSeconds": .decU64,
        "birthMicroseconds": .integer(0, 999999)
    ])
    private static let release = Rule.object(["ref": .ref, "version": .version, "commit": .oid, "directoryId": fsID])
    private static let plan = Rule.object([
        "pin": .pin, "previous": release, "candidate": release, "homeId": fsID, "instanceId": .uuid,
        "port": .integer(1, 65535), "snapshotDirectoryId": fsID, "updateRequestsABI": one
    ])
    static func validatePlan(_ value: Plan) throws {
        try plan.check(BackendControlJSON.object(JSONEncoder().encode(value)))
    }
    static func validatePin(_ value: Pin) throws {
        try Rule.pin.check(BackendControlJSON.object(JSONEncoder().encode(value)))
    }
    private static func asciiAlphaNumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
    private static func hex(_ text: String) -> Bool {
        text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func transaction(_ text: String) -> Bool { text.utf8.count == 32 && hex(text) }

    private static func rule(_ op: Operation, body: [String: Any]) -> Rule {
        switch op {
        case .hello: return .object(["backend": .oneOf(["zig"]), "version": .version, "commit": .optional(.oid), "controlProtocol": one])
        case .activeReady: return .object(["port": .integer(1, 65535), "instanceId": .uuid, "version": .version, "commit": .optional(.oid)])
        case .updateCapabilities: return .object(["embeddedSelfupdate": one, "updateRequestsABI": one])
        case .prepare: return .object(["pin": .pin, "candidateRef": .ref])
        case .prepared:
            if body["result"] as? String == "reserved" {
                return .object(["result": .oneOf(["reserved"]), "transaction": .text(32, 32), "plan": plan])
            }
            return .object(["result": .oneOf(["rejected"]), "reason": .oneOf(["busy", "ineligible", "resources", "control_abi"])])
        case .bind: return .object(["role": roles, "plan": plan])
        case .commit, .standbyPrepare: return .object(["swappingAt": u53])
        case .lockTransfer, .lockGranted: return .object(["handoff": handoff, "source": participant, "recipient": participant, "homeId": fsID])
        case .published, .adopted, .lockConfirmed, .drained: return .object(["handoff": handoff])
        case .oldReaped: return .object(["generation": u53, "swappingAt": u53])
        case .snapshotReady: return .object(["snapshotId": fsID, "schemaVersion": uint0, "updateRequestsABI": one])
        case .launch: return .object(["role": .oneOf(["candidate", "previous"])])
        case .spawned: return .object(["child": participant])
        case .standbyReady: return .object(["instanceId": .uuid, "version": .version, "commit": .oid, "schemaVersion": uint0, "updateRequestsABI": one])
        case .standbyFailed: return .object(["reason": .oneOf(["migration", "control_abi", "instance", "home", "resources"])])
        case .candidateReaped: return .object(["generation": u53])
        case .restored: return .object(["schemaVersion": uint0, "updateRequestsABI": one])
        case .activeConfirmed: return .object(["child": participant, "outcome": outcome])
        case .terminalPropose: return .object(["outcome": outcome])
        case .complete, .completeACK: return .object(["pin": .pin, "swappingAt": u53, "outcome": outcome])
        default: return .object([:])
        }
    }

    static func decode(_ bytes: Data) throws -> Envelope {
        guard !bytes.isEmpty, bytes.count <= maximumFrameBytes else { throw Violation.limit }
        let object: [String: Any]
        do { object = try BackendControlJSON.object(bytes) } catch { throw Violation.malformed }
        try Rule.object(["v": one, "op": .anyText, "epoch": .text(32, 32), "tx": .text(0, 32),
                         "generation": u53, "seq": u53, "body": .object([:])]).checkEnvelope(object)
        guard let op = Operation(rawValue: object["op"] as! String), let body = object["body"] as? [String: Any],
              transaction(object["epoch"] as! String), (object["tx"] as! String).isEmpty || transaction(object["tx"] as! String) else { throw Violation.malformed }
        try rule(op, body: body).check(body)
        if op == .lockTransfer || op == .lockGranted {
            let source = body["source"] as! [String: Any]
            let recipient = body["recipient"] as! [String: Any]
            let roles = (source["role"] as! String) + "_to_" + (recipient["role"] as! String)
            guard roles == body["handoff"] as? String else { throw Violation.malformed }
        }
        if op == .prepared, let tx = body["transaction"] as? String, !transaction(tx) { throw Violation.malformed }
        let bodyBytes = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let decoder = JSONDecoder()
        let typedBody: Body
        switch op {
        case .hello: typedBody = .hello(try decoder.decode(Hello.self, from: bodyBytes))
        case .activeReady: typedBody = .activeReady(try decoder.decode(ActiveReady.self, from: bodyBytes))
        case .updateCapabilities: typedBody = .capabilities(try decoder.decode(Capabilities.self, from: bodyBytes))
        case .prepare: typedBody = .prepare(try decoder.decode(Prepare.self, from: bodyBytes))
        case .bind: typedBody = .bind(try decoder.decode(Bind.self, from: bodyBytes))
        case .commit, .standbyPrepare: typedBody = .swapping(try decoder.decode(Swapping.self, from: bodyBytes))
        case .lockTransfer, .lockGranted: typedBody = .grantFacts(try decoder.decode(GrantFacts.self, from: bodyBytes))
        case .published, .adopted, .lockConfirmed, .drained: typedBody = .transfer(try decoder.decode(Transfer.self, from: bodyBytes))
        case .oldReaped: typedBody = .oldReaped(try decoder.decode(OldReaped.self, from: bodyBytes))
        case .snapshotReady: typedBody = .snapshotReady(try decoder.decode(SnapshotReady.self, from: bodyBytes))
        case .launch: typedBody = .launch(try decoder.decode(Launch.self, from: bodyBytes))
        case .spawned: typedBody = .spawned(try decoder.decode(Spawned.self, from: bodyBytes))
        case .standbyReady: typedBody = .standbyReady(try decoder.decode(StandbyReady.self, from: bodyBytes))
        case .standbyFailed: typedBody = .standbyFailed(try decoder.decode(StandbyFailed.self, from: bodyBytes))
        case .candidateReaped: typedBody = .generation(try decoder.decode(Generation.self, from: bodyBytes))
        case .restored: typedBody = .restored(try decoder.decode(Restored.self, from: bodyBytes))
        case .activeConfirmed: typedBody = .activeConfirmed(try decoder.decode(ActiveConfirmed.self, from: bodyBytes))
        case .terminalPropose: typedBody = .terminal(try decoder.decode(Terminal.self, from: bodyBytes))
        case .complete, .completeACK: typedBody = .complete(try decoder.decode(Complete.self, from: bodyBytes))
        case .prepared:
            typedBody = body["result"] as? String == "reserved"
                ? .reserved(try decoder.decode(Reserved.self, from: bodyBytes))
                : .rejected(try decoder.decode(Rejected.self, from: bodyBytes))
        default: typedBody = .empty
        }
        return Envelope(op: op, epoch: object["epoch"] as! String, tx: object["tx"] as! String,
                        generation: (object["generation"] as! NSNumber).uint64Value,
                        seq: (object["seq"] as! NSNumber).uint64Value, body: typedBody)
    }

    static func encode(_ envelope: Envelope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bodyBytes: Data
        switch envelope.body {
        case .empty: bodyBytes = Data("{}".utf8)
        case let .hello(payload): bodyBytes = try encoder.encode(payload)
        case let .activeReady(payload): bodyBytes = try encoder.encode(payload)
        case let .capabilities(payload): bodyBytes = try encoder.encode(payload)
        case let .prepare(payload): bodyBytes = try encoder.encode(payload)
        case let .reserved(payload): bodyBytes = try encoder.encode(payload)
        case let .rejected(payload): bodyBytes = try encoder.encode(payload)
        case let .bind(payload): bodyBytes = try encoder.encode(payload)
        case let .swapping(payload): bodyBytes = try encoder.encode(payload)
        case let .grantFacts(payload): bodyBytes = try encoder.encode(payload)
        case let .transfer(payload): bodyBytes = try encoder.encode(payload)
        case let .oldReaped(payload): bodyBytes = try encoder.encode(payload)
        case let .snapshotReady(payload): bodyBytes = try encoder.encode(payload)
        case let .launch(payload): bodyBytes = try encoder.encode(payload)
        case let .spawned(payload): bodyBytes = try encoder.encode(payload)
        case let .standbyReady(payload): bodyBytes = try encoder.encode(payload)
        case let .standbyFailed(payload): bodyBytes = try encoder.encode(payload)
        case let .generation(payload): bodyBytes = try encoder.encode(payload)
        case let .restored(payload): bodyBytes = try encoder.encode(payload)
        case let .activeConfirmed(payload): bodyBytes = try encoder.encode(payload)
        case let .terminal(payload): bodyBytes = try encoder.encode(payload)
        case let .complete(payload): bodyBytes = try encoder.encode(payload)
        }
        let object: [String: Any] = ["v": 1, "op": envelope.op.rawValue, "epoch": envelope.epoch,
            "tx": envelope.tx, "generation": envelope.generation, "seq": envelope.seq,
            "body": try JSONSerialization.jsonObject(with: bodyBytes)]
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        guard try decode(bytes) == envelope else { throw Violation.malformed }
        return bytes
    }

    static func frame(_ envelope: Envelope) throws -> Data {
        let bytes = try encode(envelope)
        let length = UInt32(bytes.count)
        return Data([UInt8((length >> 24) & 255), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255)]) + bytes
    }

    struct StreamDecoder {
        private(set) var buffered = Data()
        private var partialStarted: ContinuousClock.Instant?
        let partialTimeout: Duration

        init(partialTimeout: Duration = .seconds(3)) { self.partialTimeout = partialTimeout }

        mutating func append(_ bytes: Data, at now: ContinuousClock.Instant = .now) throws {
            try checkDeadline(at: now)
            guard bytes.count <= maximumQueuedBytes - buffered.count else { throw Violation.limit }
            let oldPartial = try partialOffset()
            buffered.append(bytes)
            let newPartial = try partialOffset()
            if newPartial == nil { partialStarted = nil }
            else if oldPartial == nil || oldPartial != newPartial { partialStarted = now }
        }
        private func partialOffset() throws -> Int? {
            var offset = 0
            while offset < buffered.count {
                guard buffered.count - offset >= 4 else { return offset }
                let length = buffered.dropFirst(offset).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                guard length > 0, length <= maximumFrameBytes else { throw Violation.limit }
                guard buffered.count - offset >= Int(length) + 4 else { return offset }
                offset += Int(length) + 4
            }
            return nil
        }
        func checkDeadline(at now: ContinuousClock.Instant = .now) throws {
            guard let partialStarted, try partialOffset() != nil else { return }
            guard now < partialStarted.advanced(by: partialTimeout) else { throw Violation.timeout }
        }
        mutating func next(at now: ContinuousClock.Instant = .now) throws -> Envelope? {
            try checkDeadline(at: now)
            guard buffered.count >= 4 else { return nil }
            let length = buffered.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length > 0, length <= maximumFrameBytes else { throw Violation.limit }
            guard buffered.count >= Int(length) + 4 else { return nil }
            let envelope = try decode(Data(buffered.dropFirst(4).prefix(Int(length))))
            buffered = Data(buffered.dropFirst(Int(length) + 4))
            if buffered.isEmpty { partialStarted = nil }
            return envelope
        }
    }

    struct Outbox {
        private var acknowledgements: [Data] = []
        private var commands: [Data] = []
        private var active: Data?
        private var activeIsUnwrittenCommand = false
        private(set) var queuedBytes = 0
        mutating func enqueue(_ envelope: Envelope) throws {
            let bytes = try frame(envelope)
            guard bytes.count <= maximumQueuedBytes - queuedBytes else { throw Violation.limit }
            if envelope.op.direction == nil {
                if activeIsUnwrittenCommand, let active {
                    commands.insert(active, at: 0)
                    self.active = nil
                    activeIsUnwrittenCommand = false
                }
                acknowledgements.append(bytes)
            } else { commands.append(bytes) }
            queuedBytes += bytes.count
        }
        mutating func bytes(maximum: Int) -> Data {
            guard maximum > 0 else { return Data() }
            if active == nil {
                if !acknowledgements.isEmpty { active = acknowledgements.removeFirst() }
                else if !commands.isEmpty {
                    active = commands.removeFirst()
                    activeIsUnwrittenCommand = true
                }
            }
            return Data(active?.prefix(maximum) ?? Data())
        }
        mutating func didWrite(_ count: Int) throws {
            guard let active, count >= 0, count <= active.count else { throw Violation.correlation }
            if count > 0 { activeIsUnwrittenCommand = false }
            self.active = count == active.count ? nil : Data(active.dropFirst(count))
            queuedBytes -= count
        }
    }

    struct Session {
        let epoch: String
        let generation: UInt64
        private(set) var role: Role
        private(set) var tx = ""
        private(set) var nextHost: UInt64 = 1
        private(set) var nextChild: UInt64 = 1
        private var hostPending: Envelope?
        private var childPending: Envelope?
        private var deferredResponse: (Envelope, Direction)?

        var isIdle: Bool { hostPending == nil && childPending == nil && deferredResponse == nil }

        init(epoch: String, generation: UInt64, role: Role) throws {
            guard transaction(epoch), (1...maximumInteger).contains(generation) else { throw Violation.malformed }
            self.epoch = epoch
            self.generation = generation
            self.role = role
        }

        mutating func command(_ envelope: Envelope, from direction: Direction) throws {
            _ = try encode(envelope)
            guard envelope.epoch == epoch, envelope.generation == generation,
                  envelope.op.direction == direction else { throw Violation.correlation }
            let pending = direction == .host ? hostPending : childPending
            let next = direction == .host ? nextHost : nextChild
            guard pending == nil, deferredResponse == nil, envelope.seq == next, next <= maximumInteger else { throw Violation.sequence }
            if envelope.op == .hello, envelope.seq != 1 { throw Violation.sequence }
            if envelope.op == .activeReady, envelope.tx.isEmpty, envelope.seq != 2 { throw Violation.sequence }
            if envelope.op == .prepare {
                guard role == .previous, tx.isEmpty, envelope.tx.isEmpty else { throw Violation.binding }
            } else if envelope.op == .bind {
                guard tx.isEmpty, transaction(envelope.tx), hostPending == nil, childPending == nil,
                      case let .bind(binding) = envelope.body, binding.role == role else { throw Violation.binding }
            } else {
                guard envelope.tx == tx else { throw Violation.binding }
                if [.hello, .updateCapabilities].contains(envelope.op) {
                    guard tx.isEmpty else { throw Violation.binding }
                } else if envelope.op != .activeReady {
                    guard !tx.isEmpty else { throw Violation.binding }
                }
            }
            try checkRole(envelope.op)
            if direction == .host { hostPending = envelope; nextHost += 1 }
            else { childPending = envelope; nextChild += 1 }
        }

        mutating func response(_ envelope: Envelope, from direction: Direction, fullyWritten: Bool = true) throws {
            _ = try encode(envelope)
            let command = direction == .host ? childPending : hostPending
            guard deferredResponse?.1 != direction, fullyWritten || deferredResponse == nil,
                  let command, command.op.responses.contains(envelope.op),
                  envelope.epoch == command.epoch, envelope.tx == command.tx,
                  envelope.generation == command.generation, envelope.seq == command.seq else { throw Violation.correlation }
            if command.op == .complete { guard command.body == envelope.body else { throw Violation.correlation } }
            if [.lockTransfer, .lockGranted].contains(command.op) {
                guard case let .grantFacts(grant) = command.body, case let .transfer(transfer) = envelope.body,
                      grant.handoff == transfer.handoff else { throw Violation.correlation }
            }
            if [.retired, .cancel, .bind, .prepare].contains(command.op) {
                guard (direction == .host ? hostPending : childPending) == nil else { throw Violation.binding }
            }
            if fullyWritten { try finish(envelope, direction: direction, command: command) }
            else { deferredResponse = (envelope, direction) }
        }

        mutating func responseWritten() throws {
            guard let (envelope, direction) = deferredResponse,
                  let command = direction == .host ? childPending : hostPending else { throw Violation.correlation }
            deferredResponse = nil
            try finish(envelope, direction: direction, command: command)
        }

        private mutating func finish(_ response: Envelope, direction: Direction, command: Envelope) throws {
            if command.op == .prepare, case let .reserved(reservation) = response.body {
                guard tx.isEmpty, transaction(reservation.transaction) else { throw Violation.binding }
                tx = reservation.transaction
            } else if command.op == .bind {
                guard tx.isEmpty else { throw Violation.binding }
                tx = command.tx
            } else if command.op == .retired || command.op == .cancel {
                guard !tx.isEmpty else { throw Violation.binding }
                tx = ""
                role = .previous
            }
            if direction == .host { childPending = nil } else { hostPending = nil }
        }

        private func checkRole(_ op: Operation) throws {
            let permitted: Bool
            switch op {
            case .prepare, .commit, .cancel, .quiesce: permitted = role == .previous
            case .coordinatorReady, .launch, .terminalPropose, .cleaned, .discard, .oldReaped, .candidateReaped, .activeConfirmed: permitted = role == .coordinator
            case .standbyPrepare, .activate: permitted = role != .coordinator
            case .abort: permitted = role == .candidate
            case .complete, .retired, .activeReady: permitted = role != .coordinator
            default: permitted = true
            }
            guard permitted else { throw Violation.binding }
        }
    }
}

private extension BackendUpdateWire.Rule {
    func checkEnvelope(_ object: [String: Any]) throws {
        guard case let .object(fields) = self, Set(object.keys) == Set(fields.keys),
              object["body"] is [String: Any] else { throw BackendUpdateWire.Violation.malformed }
        for (key, rule) in fields where key != "body" { try rule.check(object[key]!) }
    }
}
