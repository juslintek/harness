import Darwin
import Foundation
import SQLite3

@main
struct BackendUpdateOwnerPeer {
    enum Failure: Error { case fixture(String) }
    typealias Wire = BackendUpdateWire

    final class Peer {
        let home: URL
        let mode: String
        let version: String
        let commit: String
        let socketFD: Int32
        var healthFD: Int32 = -1
        var port: UInt16 = 0
        var session: Wire.Session
        var decoder = Wire.StreamDecoder()
        var plan: Wire.Plan?
        var sourceHandoff: Wire.Handoff?
        var outcome: Wire.Outcome = .done
        var waitingForGo = false
        var prepareNumber = 0
        let instance = "00000000-0000-4000-8000-000000000001"

        init() throws {
            guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "embedded-update",
                  ["serve", "coordinator", "standby"].contains(CommandLine.arguments[2]), setpgid(0, 0) == 0 else {
                throw Failure.fixture("fixed launch")
            }
            mode = CommandLine.arguments[2]
            let environment = ProcessInfo.processInfo.environment
            home = URL(fileURLWithPath: environment["HARNESS_HOME"]!)
            let executable = URL(fileURLWithPath: CommandLine.arguments[0])
            let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("version.json"))) as! [String: Any]
            version = metadata["version"] as! String
            commit = metadata["commit"] as! String
            let role: Wire.Role = mode == "coordinator" ? .coordinator : (mode == "serve" || version == "fixture-v1" ? .previous : .candidate)
            session = try Wire.Session(epoch: environment["HARNESS_EMBEDDED_CONTROL_EPOCH"]!,
                                       generation: UInt64(environment["HARNESS_EMBEDDED_CONTROL_GENERATION"]!)!, role: role)
            socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
            guard socketFD >= 0 else { throw Failure.fixture("socket") }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = Array(environment["HARNESS_EMBEDDED_CONTROL_SOCKET"]!.utf8) + [0]
            guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.fixture("socket path") }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard connected == 0 else { throw Failure.fixture("connect") }
            var noSignal: Int32 = 1
            _ = setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        }

        func log(_ text: String) throws {
            let path = home.appendingPathComponent("peer-events")
            let fd = open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.fixture("event log") }
            defer { close(fd) }
            let bytes = Data("\(session.generation) \(mode) \(text)\n".utf8)
            try bytes.withUnsafeBytes { buffer in
                guard write(fd, buffer.baseAddress, buffer.count) == buffer.count else { throw Failure.fixture("event write") }
            }
        }

        func writeFrame(_ envelope: Wire.Envelope) throws {
            try log("send \(envelope.op.rawValue) \(envelope.seq)")
            let bytes = try Wire.frame(envelope)
            try bytes.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let count = write(socketFD, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    guard count > 0 else { throw Failure.fixture("frame write") }
                    offset += count
                }
            }
        }

        func command(_ operation: Wire.Operation, _ body: Wire.Body = .empty) throws {
            let envelope = Wire.Envelope(op: operation, epoch: session.epoch, tx: session.tx,
                                         generation: session.generation, seq: session.nextChild, body: body)
            try session.command(envelope, from: .child)
            try writeFrame(envelope)
        }

        func reply(_ operation: Wire.Operation, to envelope: Wire.Envelope, _ body: Wire.Body = .empty) throws {
            let response = Wire.Envelope(op: operation, epoch: envelope.epoch, tx: envelope.tx,
                                         generation: envelope.generation, seq: envelope.seq, body: body)
            try session.response(response, from: .child)
            try writeFrame(response)
        }

        func database(_ sql: String) throws {
            var database: OpaquePointer?
            guard sqlite3_open_v2(home.appendingPathComponent("harness.db").path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  let database else { throw Failure.fixture("database open") }
            defer { sqlite3_close(database) }
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.fixture("database write") }
        }

        func scenario() throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent("scenario.json"))) as! [String: Any]
        }

        func prepare() throws {
            let scenario = try scenario()
            let selection = scenario[prepareNumber == 0 ? "first" : "second"] as! [String: Any]
            let pin = try JSONDecoder().decode(Wire.Pin.self, from: JSONSerialization.data(withJSONObject: selection["pin"]!))
            try command(.prepare, .prepare(.init(pin: pin, candidateRef: selection["candidateRef"] as! String)))
        }

        func listenHealth() throws {
            healthFD = socket(AF_INET, SOCK_STREAM, 0)
            guard healthFD >= 0 else { throw Failure.fixture("health socket") }
            var reuse: Int32 = 1
            _ = setsockopt(healthFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = UInt16(ProcessInfo.processInfo.environment["HARNESS_PORT"]!)!.bigEndian
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(healthFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard bound == 0, listen(healthFD, 8) == 0 else { throw Failure.fixture("health bind") }
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(healthFD, $0, &length) }
            }
            port = UInt16(bigEndian: address.sin_port)
        }

        func ready() throws {
            try listenHealth()
            try command(.activeReady, .activeReady(.init(port: port, instanceId: plan?.instanceId ?? instance, version: version, commit: commit)))
        }

        func health() throws {
            let client = accept(healthFD, nil, nil)
            guard client >= 0 else { throw Failure.fixture("health accept") }
            defer { close(client) }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            var request = [UInt8](repeating: 0, count: 8192)
            guard read(client, &request, request.count) > 0 else { throw Failure.fixture("health request") }
            if try scenario()["delayHealth"] as? Bool == true {
                try log("health-waiting")
                while !FileManager.default.fileExists(atPath: home.appendingPathComponent("release-health-\(session.generation)").path) { usleep(1000) }
            }
            let body = try JSONSerialization.data(withJSONObject: ["ok": true, "instanceId": plan?.instanceId ?? instance, "version": version])
            let response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
            _ = response.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            try log("health")
        }

        func verifyDrainOrdering(_ operation: Wire.Operation) throws {
            guard try scenario()["verifyDrainOrdering"] as? Bool == true else { return }
            let marker = home.appendingPathComponent("drain-begun-\(session.generation)-\(operation.rawValue)")
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
            while !FileManager.default.fileExists(atPath: marker.path) {
                guard ContinuousClock.now < deadline else { throw Failure.fixture("drain callback barrier \(operation.rawValue)") }
                usleep(1000)
            }
            var byte: UInt8 = 0
            let received = recv(socketFD, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            guard received == -1, errno == EAGAIN || errno == EWOULDBLOCK else {
                throw Failure.fixture("host closed before source EOF \(operation.rawValue): recv=\(received)")
            }
            var parentPID: pid_t = -1
            var parentSize = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(socketFD, SOL_LOCAL, LOCAL_PEERPID, &parentPID, &parentSize) == 0,
                  parentSize == MemoryLayout<pid_t>.size, parentPID == getppid() else {
                throw Failure.fixture("live parent identity \(operation.rawValue)")
            }
            var parentUID: uid_t = 0
            var parentGID: gid_t = 0
            guard getpeereid(socketFD, &parentUID, &parentGID) == 0, parentUID == getuid() else {
                throw Failure.fixture("live parent credentials \(operation.rawValue)")
            }
            try log("drain-order-verified \(operation.rawValue)")
        }

        func handle(_ envelope: Wire.Envelope) throws -> Bool {
            try log("recv \(envelope.op.rawValue) \(envelope.seq)")
            if envelope.op.direction == nil {
                try session.response(envelope, from: .host)
                switch envelope.op {
                case .helloACK:
                    if mode == "serve" { try ready() }
                    else { try command(.updateCapabilities, .capabilities(.init(embeddedSelfupdate: 1, updateRequestsABI: 1))) }
                case .activeReadyACK:
                    if mode == "serve" { try command(.updateCapabilities, .capabilities(.init(embeddedSelfupdate: 1, updateRequestsABI: 1))) }
                case .updateCapabilitiesACK:
                    if mode == "serve" { waitingForGo = true }
                case .prepared:
                    guard case let .reserved(reserved) = envelope.body else { throw Failure.fixture("prepare rejected") }
                    plan = reserved.plan
                    let cancelFirst = try scenario()["cancelFirst"] as? Bool == true
                    if prepareNumber == 1 || cancelFirst { try command(.cancel) }
                    else {
                        try database("UPDATE update_requests SET status='swapping', swapping_at=123 WHERE id='fixture-update'")
                        try command(.commit, .swapping(.init(swappingAt: 123)))
                    }
                case .drainedACK:
                    try verifyDrainOrdering(envelope.op)
                    if healthFD >= 0 { close(healthFD); healthFD = -1 }
                    _ = shutdown(socketFD, SHUT_RDWR)
                    close(socketFD)
                    return false
                case .terminalAccepted:
                    try FileManager.default.removeItem(at: home.appendingPathComponent(".embedded-update/\(session.tx)/rollback.db"))
                    try command(.cleaned)
                case .cleanedACK:
                    try verifyDrainOrdering(envelope.op)
                    _ = shutdown(socketFD, SHUT_RDWR)
                    close(socketFD)
                    if try scenario()["groupAliveAfterCleaned"] as? Bool == true {
                        let gate = home.appendingPathComponent("release-group-helper").path
                        let leader = getpid()
                        var helper: pid_t = 0
                        var attributes: posix_spawnattr_t?
                        var actions: posix_spawn_file_actions_t?
                        guard posix_spawnattr_init(&attributes) == 0, posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.fixture("helper spawn setup") }
                        defer { posix_spawnattr_destroy(&attributes); posix_spawn_file_actions_destroy(&actions) }
                        guard posix_spawnattr_setpgroup(&attributes, leader) == 0,
                              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else { throw Failure.fixture("helper group") }
                        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] { _ = posix_spawn_file_actions_addclose(&actions, descriptor) }
                        let executable = CommandLine.arguments[0]
                        let arguments = [executable, "fixture-group-helper", gate].map { strdup($0) }
                        defer { for argument in arguments { free(argument) } }
                        var argv = arguments + [nil]
                        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
                        let spawned = argv.withUnsafeMutableBufferPointer { argv in
                            environment.withUnsafeMutableBufferPointer { environment in
                                executable.withCString { posix_spawn(&helper, $0, &actions, &attributes, argv.baseAddress!, environment.baseAddress!) }
                            }
                        }
                        guard spawned == 0 else { throw Failure.fixture("helper spawn") }
                        try JSONSerialization.data(withJSONObject: ["pid": helper, "group": leader]).write(to: home.appendingPathComponent("group-helper.json"))
                        try log("group-helper-started")
                    }
                    if try scenario()["delayCoordinatorExit"] as? Bool == true {
                        try log("cleaned-waiting")
                        while !FileManager.default.fileExists(atPath: home.appendingPathComponent("release-coordinator").path) { usleep(1000) }
                    }
                    return false
                case .cancelACK:
                    try log("cancelled")
                default: break
                }
                return true
            }
            try session.command(envelope, from: .host)
            switch envelope.op {
            case .bind:
                guard case let .bind(binding) = envelope.body else { throw Failure.fixture("bind") }
                plan = binding.plan
                try reply(.bound, to: envelope)
                if mode == "coordinator" { try command(.coordinatorReady) }
            case .quiesce, .abort: try reply(.quiesced, to: envelope)
            case .lockTransfer:
                guard case let .grantFacts(facts) = envelope.body else { throw Failure.fixture("transfer") }
                sourceHandoff = facts.handoff
                try reply(.published, to: envelope, .transfer(.init(handoff: facts.handoff)))
            case .lockGranted:
                guard case let .grantFacts(facts) = envelope.body else { throw Failure.fixture("grant") }
                try reply(.adopted, to: envelope, .transfer(.init(handoff: facts.handoff)))
            case .lockConfirmed:
                try reply(.lockConfirmedACK, to: envelope)
                if let sourceHandoff, sourceHandoff == .previousToCoordinator || sourceHandoff == .candidateToCoordinator {
                    try command(.drained, .transfer(.init(handoff: sourceHandoff)))
                }
            case .oldReaped:
                let snapshot = home.appendingPathComponent(".embedded-update/\(session.tx)/rollback.db")
                let fd = open(snapshot.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Failure.fixture("snapshot") }
                close(fd)
                var attributes = stat()
                guard lstat(snapshot.path, &attributes) == 0 else { throw Failure.fixture("snapshot stat") }
                try reply(.snapshotReady, to: envelope, .snapshotReady(.init(snapshotId: .init(device: String(attributes.st_dev), inode: String(attributes.st_ino)), schemaVersion: 34, updateRequestsABI: 1)))
                try command(.launch, .launch(.init(role: .candidate)))
            case .standbyPrepare:
                if session.role == .candidate, try scenario()["failStandby"] as? Bool == true {
                    try reply(.standbyFailed, to: envelope, .standbyFailed(.init(reason: .migration)))
                } else {
                    try reply(.standbyReady, to: envelope, .standbyReady(.init(instanceId: plan!.instanceId, version: version, commit: commit, schemaVersion: 34, updateRequestsABI: 1)))
                }
            case .candidateReaped:
                outcome = .rolledBack
                try reply(.restored, to: envelope, .restored(.init(schemaVersion: 34, updateRequestsABI: 1)))
                try command(.launch, .launch(.init(role: .previous)))
            case .activate:
                let activationLoss = try scenario()["activationLoss"] as? String
                if activationLoss == "beforeAck" {
                    try log("activation-ack-lost")
                    _ = shutdown(socketFD, SHUT_RDWR)
                    close(socketFD)
                    return false
                }
                try reply(.activateACK, to: envelope)
                if activationLoss == "afterAck" {
                    try log("activation-ready-lost")
                    _ = shutdown(socketFD, SHUT_RDWR)
                    close(socketFD)
                    return false
                }
                try ready()
            case .activeConfirmed:
                guard case let .activeConfirmed(confirmed) = envelope.body else { throw Failure.fixture("confirmed") }
                outcome = confirmed.outcome
                try reply(.activeConfirmedACK, to: envelope)
                try command(.terminalPropose, .terminal(.init(outcome: outcome)))
            case .complete:
                guard case let .complete(completion) = envelope.body else { throw Failure.fixture("completion") }
                try database("UPDATE update_requests SET status='\(completion.outcome.rawValue)' WHERE id='fixture-update'")
                try reply(.completeACK, to: envelope, envelope.body)
            case .retired:
                try reply(.retiredACK, to: envelope)
                try log("retired")
                if try scenario()["second"] != nil { prepareNumber = 1; waitingForGo = true }
            case .discard:
                try reply(.discarded, to: envelope)
                try verifyDrainOrdering(.discarded)
                guard shutdown(socketFD, SHUT_WR) == 0 else { throw Failure.fixture("discard source EOF") }
                var byte: UInt8 = 0
                guard read(socketFD, &byte, 1) == 0 else { throw Failure.fixture("discard EOF") }
                close(socketFD)
                return false
            default: throw Failure.fixture("unexpected command")
            }
            return true
        }

        func run() throws {
            try command(.hello, .hello(.init(backend: "zig", version: version, commit: commit, controlProtocol: 1)))
            while true {
                if waitingForGo, FileManager.default.fileExists(atPath: home.appendingPathComponent(prepareNumber == 0 ? "go" : "go-second").path) {
                    waitingForGo = false
                    try prepare()
                }
                var descriptors = [pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0), pollfd(fd: healthFD, events: Int16(POLLIN), revents: 0)]
                guard poll(&descriptors, nfds_t(descriptors.count), 10) >= 0 else { throw Failure.fixture("poll") }
                if descriptors[1].revents & Int16(POLLIN) != 0 { try health() }
                if descriptors[0].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                    var bytes = [UInt8](repeating: 0, count: 65536)
                    let count = read(socketFD, &bytes, bytes.count)
                    if count == 0 { return }
                    guard count > 0 else { throw Failure.fixture("frame read") }
                    try decoder.append(Data(bytes.prefix(count)))
                    while let envelope = try decoder.next() { if try !handle(envelope) { return } }
                }
                try decoder.checkDeadline()
            }
        }
    }

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "fixture-group-helper" {
            CommandLine.arguments[2].withCString { path in while access(path, F_OK) != 0 { usleep(1000) } }
            return
        }
        do { try Peer().run() }
        catch {
            let message = Data("fixture peer failed: \(error)\n".utf8)
            FileHandle.standardError.write(message)
            if let home = ProcessInfo.processInfo.environment["HARNESS_HOME"] {
                try? message.write(to: URL(fileURLWithPath: home).appendingPathComponent("peer-failure-\(getpid())"))
            }
            exit(1)
        }
    }
}
