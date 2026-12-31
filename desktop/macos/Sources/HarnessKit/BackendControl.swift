import CoreFoundation
import Darwin
import Foundation

private struct BackendControlFileIdentity {
    let device: dev_t
    let inode: ino_t

    init(_ value: stat) {
        device = value.st_dev
        inode = value.st_ino
    }

    func matches(_ value: stat) -> Bool {
        device == value.st_dev && inode == value.st_ino
    }
}

private final class BackendControlEndpointResources {
    var listener: Int32 = -1
    var directoryFD: Int32 = -1
    var directoryPath: String?
    var directoryIdentity: BackendControlFileIdentity?
    var socketIdentity: BackendControlFileIdentity?

    deinit { shutdown() }

    func shutdown() {
        if listener >= 0 { close(listener); listener = -1 }
        if directoryFD >= 0 {
            var socketStat = stat()
            if fstatat(directoryFD, "control", &socketStat, AT_SYMLINK_NOFOLLOW) == 0,
               socketIdentity?.matches(socketStat) == true {
                _ = unlinkat(directoryFD, "control", 0)
            }
            close(directoryFD)
            directoryFD = -1
        }
        if let directoryPath {
            var directoryStat = stat()
            if lstat(directoryPath, &directoryStat) == 0, directoryIdentity?.matches(directoryStat) == true {
                _ = rmdir(directoryPath)
            }
        }
        directoryPath = nil
        directoryIdentity = nil
        socketIdentity = nil
    }
}

@MainActor
final class BackendControlServer {
    struct Endpoint: Equatable {
        let path: String
        let epoch: String
    }

    struct Readiness {
        let process: Process
        let generation: UInt64
        let port: UInt16
        let instanceId: String
        let version: String
        let commit: String?
    }

    enum ControlError: Error, Equatable {
        case system(String, Int32)
        case identityQuery(String, Int32)
        case identitySize(String, expected: UInt32, actual: UInt32)
        case identityMismatch
        case registration
        case protocolViolation
        case disconnected
        case timeout
    }

    private struct Registration {
        let process: Process
        let generation: UInt64
        let token: Data
        let epoch: String
        var role: BackendUpdateWire.Role?
        let gated: Bool
        var connected = false
        var closedForDrain = false
    }

    private final class Connection {
        let fd: Int32
        let process: Process
        let generation: UInt64
        let epoch: String
        var input = Data()
        var output = Data()
        var outputOffset = 0
        var stage = 0
        var version = ""
        var commit: String?
        var deadline: ContinuousClock.Instant
        var partialDeadline: ContinuousClock.Instant?
        var session: BackendUpdateWire.Session?
        var inbox: BackendUpdateWire.StreamDecoder
        var outbox = BackendUpdateWire.Outbox()
        let gated: Bool
        var capabilities = false
        var pendingChild: BackendUpdateWire.Envelope?
        var frameRemaining: Int?
        var frameIsResponse = false
        var commandDeadline: ContinuousClock.Instant?
        var outboundResponse: BackendUpdateWire.Envelope?
        var pendingReadiness: Readiness?
        var expectedClosingResponse: BackendUpdateWire.Envelope?
        var deliveringResponse: BackendUpdateWire.Envelope?
        var drainPeer: Peer?
        var drainDeadline: ContinuousClock.Instant?
        var readOnlyDrain = false

        deinit { close(fd) }

        init(fd: Int32, registration: Registration, epoch: String, timeout: Duration, deadline: ContinuousClock.Instant) throws {
            self.fd = fd
            process = registration.process
            generation = registration.generation
            self.epoch = epoch
            self.deadline = deadline
            gated = registration.gated
            inbox = BackendUpdateWire.StreamDecoder(partialTimeout: timeout)
            if let role = registration.role {
                session = try BackendUpdateWire.Session(epoch: epoch, generation: registration.generation, role: role)
            }
        }
    }

    struct Failure {
        enum Origin {
            case listener(epoch: String)
            case unregisteredPeer(epoch: String)
            case registered(process: Process, generation: UInt64, epoch: String)
        }
        let origin: Origin
        let error: ControlError
    }

    struct Peer {
        let process: Process
        let generation: UInt64
        let epoch: String
        let role: BackendUpdateWire.Role
    }

    var onCommand: ((Peer, BackendUpdateWire.Envelope) -> Void)?
    var onResponse: ((Peer, BackendUpdateWire.Envelope) -> Void)?
    var onDrained: ((Peer) -> Void)?
    var onResponseWritten: ((Peer, BackendUpdateWire.Envelope) -> Void)?
    var onCapabilities: ((Peer, BackendUpdateWire.Capabilities) -> Void)?
    var onReady: ((Readiness) -> Void)?
    var onFailure: ((Failure) -> Void)?
    private(set) var endpoint: Endpoint?
    private let resources = BackendControlEndpointResources()
    private var listener: Int32 {
        get { resources.listener }
        set { resources.listener = newValue }
    }
    private var directoryFD: Int32 {
        get { resources.directoryFD }
        set { resources.directoryFD = newValue }
    }
    private var directoryPath: String? {
        get { resources.directoryPath }
        set { resources.directoryPath = newValue }
    }
    private var directoryIdentity: BackendControlFileIdentity? {
        get { resources.directoryIdentity }
        set { resources.directoryIdentity = newValue }
    }
    private var socketIdentity: BackendControlFileIdentity? {
        get { resources.socketIdentity }
        set { resources.socketIdentity = newValue }
    }
    private var registrations: [UInt64: Registration] = [:]
    private var connections: [UInt64: Connection] = [:]
    private var legacyGeneration: UInt64?
    private var polling: Task<Void, Never>?
    private let timeout: Duration
    private let clock = ContinuousClock()
    private var usedGenerations = Set<UInt64>()

    init(timeout: Duration = .seconds(3)) {
        self.timeout = timeout
    }

    func start() throws -> Endpoint {
        guard listener == -1, endpoint == nil else { throw ControlError.registration }
        var template = Array("/tmp/hc.XXXXXX".utf8CString)
        guard let directory = mkdtemp(&template) else { throw system("mkdtemp") }
        let path = String(cString: directory)
        directoryPath = path
        do {
            directoryFD = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directoryFD >= 0 else { throw system("open directory") }
            var directoryStat = stat()
            guard fstat(directoryFD, &directoryStat) == 0 else { throw system("fstat directory") }
            directoryIdentity = BackendControlFileIdentity(directoryStat)
            guard directoryStat.st_uid == getuid(), directoryStat.st_mode & 0o777 == 0o700 else {
                throw ControlError.identityMismatch
            }
            let socketPath = path + "/control"
            guard !socketPath.utf8.contains(0), socketPath.utf8.count < 104 else {
                throw ControlError.protocolViolation
            }
            listener = socket(AF_UNIX, SOCK_STREAM, 0)
            guard listener >= 0 else { throw system("socket") }
            try configure(listener)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of: &address.sun_path) { bytes in
                bytes.copyBytes(from: socketPath.utf8CString.map { UInt8(bitPattern: $0) })
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else { throw system("bind") }
            var socketStat = stat()
            guard fstatat(directoryFD, "control", &socketStat, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw system("stat socket")
            }
            socketIdentity = BackendControlFileIdentity(socketStat)
            guard fchmodat(directoryFD, "control", 0o600, 0) == 0 else { throw system("chmod socket") }
            guard fstatat(directoryFD, "control", &socketStat, AT_SYMLINK_NOFOLLOW) == 0,
                  socketStat.st_mode & S_IFMT == S_IFSOCK, socketStat.st_mode & 0o777 == 0o600,
                  socketStat.st_uid == getuid(), socketIdentity?.matches(socketStat) == true else {
                throw ControlError.identityMismatch
            }
            guard listen(listener, 4) == 0 else { throw system("listen") }
            let endpoint = Endpoint(path: socketPath, epoch: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            self.endpoint = endpoint
            polling = Task { [weak self] in
                while !Task.isCancelled {
                    guard self?.listener ?? -1 >= 0 else { return }
                    self?.poll()
                    do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                }
            }
            return endpoint
        } catch {
            shutdown()
            throw error
        }
    }

    func register(_ process: Process, generation: UInt64) throws {
        let registration = try makeRegistration(process, generation: generation, role: nil, gated: false)
        if let legacyGeneration {
            registrations.removeValue(forKey: legacyGeneration)
            connections.removeValue(forKey: legacyGeneration)
        }
        legacyGeneration = generation
        registrations[generation] = registration
        usedGenerations.insert(generation)
    }

    func register(_ process: Process, generation: UInt64, role: BackendUpdateWire.Role, gated: Bool = false) throws {
        guard !registrations.values.contains(where: { currentRole($0) == role }),
              role == .previous || gated else { throw ControlError.registration }
        let registration = try makeRegistration(process, generation: generation, role: role, gated: gated)
        registrations[generation] = registration
        usedGenerations.insert(generation)
    }

    private func makeRegistration(_ process: Process, generation: UInt64, role: BackendUpdateWire.Role?, gated: Bool) throws -> Registration {
        guard listener >= 0, let endpoint, process.isRunning, generation > 0, generation <= BackendUpdateWire.maximumInteger,
              !usedGenerations.contains(generation),
              !registrations.values.contains(where: { $0.process === process && !(role == nil && $0.generation == legacyGeneration) }) else { throw ControlError.registration }
        return Registration(process: process, generation: generation, token: try taskToken(process.processIdentifier), epoch: endpoint.epoch, role: role, gated: gated)
    }

    private func currentRole(_ registration: Registration) -> BackendUpdateWire.Role? {
        connections[registration.generation]?.session?.role ?? registration.role
    }

    func participant(process: Process, generation: UInt64) throws -> BackendUpdateWire.Participant {
        guard let registration = registrations[generation], registration.process === process,
              registration.generation == generation, !registration.closedForDrain, process.isRunning,
              let role = currentRole(registration) else { throw ControlError.registration }
        let participant = try kernelParticipant(process: process, generation: generation, role: role)
        let token = participant.auditToken.withUnsafeBytes { Data($0) }
        guard token == registration.token else { throw ControlError.identityMismatch }
        return participant
    }

    func validateChildForShutdown(process: Process, expected: BackendUpdateWire.Participant) throws {
        guard try kernelParticipant(process: process, generation: expected.generation, role: expected.role) == expected else {
            throw ControlError.identityMismatch
        }
    }

    private func kernelParticipant(process: Process, generation: UInt64, role: BackendUpdateWire.Role) throws -> BackendUpdateWire.Participant {
        guard process.isRunning else { throw ControlError.identityMismatch }
        let token = try taskToken(process.processIdentifier)
        guard token.count == 32 else { throw ControlError.identityMismatch }
        var identity = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let count = withUnsafeMutablePointer(to: &identity) {
            proc_pidinfo(process.processIdentifier, PROC_PIDTBSDINFO, 0, $0, size)
        }
        guard count == size else { throw ControlError.identityQuery("PROC_PIDTBSDINFO", errno) }
        guard identity.pbi_pid == UInt32(process.processIdentifier), identity.pbi_uid == geteuid(),
              identity.pbi_ppid == UInt32(ProcessInfo.processInfo.processIdentifier),
              identity.pbi_start_tvusec <= 999_999,
              try taskToken(process.processIdentifier) == token, process.isRunning else {
            throw ControlError.identityMismatch
        }
        let words = token.withUnsafeBytes { bytes in
            (0..<8).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
        }
        guard words[1] == identity.pbi_uid, words[5] == identity.pbi_pid else { throw ControlError.identityMismatch }
        return BackendUpdateWire.Participant(role: role, generation: generation, pid: identity.pbi_pid,
                                             uid: identity.pbi_uid, auditToken: words,
                                             birthSeconds: String(identity.pbi_start_tvsec),
                                             birthMicroseconds: identity.pbi_start_tvusec)
    }

    func isRegistered(process: Process, generation: UInt64, epoch: String) -> Bool {
        guard let registration = registrations[generation] else { return false }
        return registration.process === process && registration.generation == generation && registration.epoch == epoch
    }

    func retire(_ process: Process, generation: UInt64) {
        guard registrations[generation]?.process === process else { return }
        registrations.removeValue(forKey: generation)
        connections.removeValue(forKey: generation)
        if legacyGeneration == generation { legacyGeneration = nil }
    }

    func shutdown() {
        polling?.cancel()
        polling = nil
        registrations.removeAll()
        connections.removeAll()
        legacyGeneration = nil
        resources.shutdown()
        endpoint = nil
    }

    @discardableResult
    func send(_ operation: BackendUpdateWire.Operation, body: BackendUpdateWire.Body = .empty,
              to process: Process, generation: UInt64, transaction: String? = nil) throws -> BackendUpdateWire.Envelope {
        let connection = try ownedConnection(process, generation: generation)
        guard var session = connection.session, connection.capabilities, connection.drainPeer == nil else { throw ControlError.protocolViolation }
        let command = BackendUpdateWire.Envelope(op: operation, epoch: session.epoch, tx: transaction ?? session.tx,
                                                generation: generation, seq: session.nextHost, body: body)
        try session.command(command, from: .host)
        var outbox = connection.outbox
        try outbox.enqueue(command)
        connection.session = session
        connection.outbox = outbox
        connection.commandDeadline = clock.now.advanced(by: timeout)
        connection.deadline = clock.now.advanced(by: timeout)
        return command
    }

    func respond(_ operation: BackendUpdateWire.Operation, body: BackendUpdateWire.Body = .empty,
                 to command: BackendUpdateWire.Envelope, process: Process, generation: UInt64) throws {
        let connection = try ownedConnection(process, generation: generation)
        guard connection.pendingChild == command, var session = connection.session else { throw ControlError.protocolViolation }
        let response = BackendUpdateWire.Envelope(op: operation, epoch: command.epoch, tx: command.tx,
                                                 generation: generation, seq: command.seq, body: body)
        guard connection.expectedClosingResponse == nil || connection.expectedClosingResponse == response else {
            throw ControlError.protocolViolation
        }
        try session.response(response, from: .host, fullyWritten: false)
        var outbox = connection.outbox
        try outbox.enqueue(response)
        connection.session = session
        connection.outbox = outbox
        connection.pendingChild = nil
        connection.outboundResponse = response
        connection.deadline = clock.now.advanced(by: timeout)
    }

    func hello(process: Process, generation: UInt64) throws -> BackendUpdateWire.Hello {
        let connection = try ownedConnection(process, generation: generation)
        guard connection.session != nil, connection.capabilities, connection.drainPeer == nil,
              connection.outboundResponse?.op != .updateCapabilitiesACK else { throw ControlError.protocolViolation }
        return BackendUpdateWire.Hello(backend: "zig", version: connection.version, commit: connection.commit, controlProtocol: 1)
    }

    func expectDrain(afterRespondingTo command: BackendUpdateWire.Envelope, process: Process, generation: UInt64) throws {
        let connection = try ownedConnection(process, generation: generation)
        guard connection.drainPeer == nil, connection.pendingChild == command,
              command.op == .drained || command.op == .cleaned,
              connection.outbox.queuedBytes == 0, connection.outboundResponse == nil,
              connection.frameRemaining == nil else { throw ControlError.protocolViolation }
        let operation: BackendUpdateWire.Operation = command.op == .drained ? .drainedACK : .cleanedACK
        let response = BackendUpdateWire.Envelope(op: operation, epoch: command.epoch, tx: command.tx,
                                                 generation: generation, seq: command.seq, body: .empty)
        guard var closingSession = connection.session else { throw ControlError.registration }
        try closingSession.response(response, from: .host)
        guard closingSession.isIdle else { throw ControlError.protocolViolation }
        connection.expectedClosingResponse = response
        connection.drainPeer = try peer(connection)
        registrations[generation]?.closedForDrain = true
    }

    func expectDrain(after response: BackendUpdateWire.Envelope, process: Process, generation: UInt64) throws {
        let connection = try ownedConnection(process, generation: generation)
        guard response.op == .discarded, connection.deliveringResponse == response,
              connection.drainPeer == nil else { throw ControlError.protocolViolation }
        connection.drainPeer = try peer(connection)
        registrations[generation]?.closedForDrain = true
        try beginDrain(connection)
    }

    private func beginDrain(_ connection: Connection) throws {
        guard let captured = connection.drainPeer, connection.session?.isIdle == true,
              connection.session?.role == captured.role, connection.outbox.queuedBytes == 0,
              connection.inbox.buffered.isEmpty, connection.pendingChild == nil,
              connection.outboundResponse == nil, connection.frameRemaining == nil,
              registrations[connection.generation]?.process === connection.process,
              registrations[connection.generation]?.closedForDrain == true else { throw ControlError.protocolViolation }
        connection.readOnlyDrain = true
        connection.drainDeadline = clock.now.advanced(by: timeout)
        connection.commandDeadline = nil
    }

    private func pollDrain(_ connection: Connection) throws {
        guard let captured = connection.drainPeer, connection.readOnlyDrain,
              registrations[connection.generation]?.process === captured.process,
              registrations[connection.generation]?.closedForDrain == true,
              let deadline = connection.drainDeadline else { throw ControlError.registration }
        guard clock.now < deadline else { throw ControlError.timeout }
        var byte: UInt8 = 0
        let received = Darwin.read(connection.fd, &byte, 1)
        if received == 0 {
            connections.removeValue(forKey: connection.generation)
            onDrained?(captured)
        } else if received > 0 { throw ControlError.protocolViolation }
        else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { throw system("drain read") }
    }

    private func ownedConnection(_ process: Process, generation: UInt64) throws -> Connection {
        guard let connection = connections[generation], connection.process === process, !connection.readOnlyDrain else { throw ControlError.registration }
        try authenticate(connection.fd, process: process, generation: generation)
        return connection
    }

    private func peer(_ connection: Connection) throws -> Peer {
        guard let session = connection.session else { throw ControlError.registration }
        return Peer(process: connection.process, generation: connection.generation, epoch: session.epoch, role: session.role)
    }

    private func system(_ operation: String) -> ControlError { .system(operation, errno) }

    private func configure(_ fd: Int32) throws {
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw system("fcntl") }
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw system("SO_NOSIGPIPE")
        }
    }

    private func taskToken(_ pid: pid_t) throws -> Data {
        var taskName: mach_port_t = 0
        let named = task_name_for_pid(mach_task_self_, pid, &taskName)
        guard named == KERN_SUCCESS else { throw ControlError.identityQuery("task_name_for_pid", named) }
        defer { mach_port_deallocate(mach_task_self_, taskName) }
        var token = audit_token_t()
        let expected = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        var count = expected
        let queried = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(expected)) {
                task_info(taskName, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard queried == KERN_SUCCESS else { throw ControlError.identityQuery("TASK_AUDIT_TOKEN", queried) }
        guard count == expected else { throw ControlError.identitySize("TASK_AUDIT_TOKEN", expected: expected, actual: count) }
        return withUnsafeBytes(of: token) { Data($0) }
    }

    private func authenticate(_ fd: Int32, process: Process, generation: UInt64) throws {
        guard let registration = registrations[generation], registration.process === process, registration.generation == generation,
              process.isRunning else { throw ControlError.registration }
        var peerPID: pid_t = -1
        var pidSize = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidSize) == 0 else {
            throw ControlError.identityQuery("LOCAL_PEERPID", errno)
        }
        guard pidSize == MemoryLayout<pid_t>.size else {
            throw ControlError.identitySize("LOCAL_PEERPID", expected: UInt32(MemoryLayout<pid_t>.size), actual: pidSize)
        }
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0 else { throw ControlError.identityQuery("getpeereid", errno) }
        guard peerPID == process.processIdentifier, peerUID == getuid() else { throw ControlError.identityMismatch }
        var token = audit_token_t()
        var tokenSize = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenSize) == 0 else {
            throw ControlError.identityQuery("LOCAL_PEERTOKEN", errno)
        }
        guard tokenSize == MemoryLayout<audit_token_t>.size else {
            throw ControlError.identitySize("LOCAL_PEERTOKEN", expected: UInt32(MemoryLayout<audit_token_t>.size), actual: tokenSize)
        }
        let peerToken = withUnsafeBytes(of: token) { Data($0) }
        let freshToken = try taskToken(peerPID)
        guard peerToken == freshToken, freshToken == registration.token, process.isRunning else {
            throw ControlError.identityMismatch
        }
    }

    private func poll() {
        for _ in 0..<4 {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { break }
                let failure = Failure(origin: .listener(epoch: endpoint?.epoch ?? ""), error: system("accept"))
                shutdown()
                onFailure?(failure)
                return
            }
            do {
                try configure(fd)
                var matched: Registration?
                for registration in registrations.values where !registration.connected {
                    if (try? authenticate(fd, process: registration.process, generation: registration.generation)) != nil {
                        matched = registration
                        break
                    }
                }
                guard let registration = matched, let endpoint else { throw ControlError.registration }
                let connection = try Connection(fd: fd, registration: registration, epoch: endpoint.epoch,
                                                timeout: timeout, deadline: clock.now.advanced(by: timeout))
                registrations[registration.generation]?.connected = true
                connections[registration.generation] = connection
            } catch {
                close(fd)
                onFailure?(Failure(origin: .unregisteredPeer(epoch: endpoint?.epoch ?? ""),
                                   error: error as? ControlError ?? .protocolViolation))
            }
        }
        for connection in Array(connections.values) {
            guard connections[connection.generation] === connection else { continue }
            if connection.session == nil { pollLegacy(connection) }
            else { pollUpdate(connection) }
        }
    }

    private func pollLegacy(_ connection: Connection) {
        do {
            guard connection.process.isRunning, registrations[connection.generation]?.process === connection.process,
                  registrations[connection.generation]?.generation == connection.generation else { throw ControlError.registration }
            if (connection.stage < 2 || !connection.output.isEmpty) && clock.now >= connection.deadline {
                throw ControlError.timeout
            }
            if let partialDeadline = connection.partialDeadline, clock.now >= partialDeadline { throw ControlError.timeout }
            if !connection.output.isEmpty {
                try authenticate(connection.fd, process: connection.process, generation: connection.generation)
                let written = connection.output.withUnsafeBytes { bytes in
                    Darwin.write(connection.fd, bytes.baseAddress!.advanced(by: connection.outputOffset), bytes.count - connection.outputOffset)
                }
                if written > 0 {
                    connection.outputOffset += written
                    if connection.outputOffset == connection.output.count {
                        connection.output = Data()
                        connection.outputOffset = 0
                    }
                } else if written == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    throw ControlError.disconnected
                }
                return
            }
            var bytes = [UInt8](repeating: 0, count: 8192)
            let received = Darwin.read(connection.fd, &bytes, min(bytes.count, 131_076 - connection.input.count))
            if received == 0 { throw ControlError.disconnected }
            if received < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return }
                throw system("read")
            }
            if connection.input.isEmpty { connection.partialDeadline = clock.now.advanced(by: timeout) }
            connection.input.append(contentsOf: bytes.prefix(received))
            guard connection.input.count >= 4 else { return }
            let length = connection.input.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length > 0, length <= 131_072 else { throw ControlError.protocolViolation }
            guard connection.input.count >= Int(length) + 4 else { return }
            guard connection.input.count == Int(length) + 4 else { throw ControlError.protocolViolation }
            let body = Data(connection.input.dropFirst(4))
            connection.input = Data()
            connection.partialDeadline = nil
            try authenticate(connection.fd, process: connection.process, generation: connection.generation)
            try dispatch(body, connection: connection)
        } catch {
            connections.removeValue(forKey: connection.generation)
            onFailure?(Failure(origin: .registered(process: connection.process, generation: connection.generation,
                                                   epoch: connection.epoch),
                               error: error as? ControlError ?? .protocolViolation))
        }
    }

    private func pollUpdate(_ connection: Connection) {
        do {
            if connection.readOnlyDrain {
                try pollDrain(connection)
                return
            }
            try authenticate(connection.fd, process: connection.process, generation: connection.generation)
            try connection.inbox.checkDeadline(at: clock.now)
            if (connection.stage < 2 || connection.outbox.queuedBytes > 0 || connection.pendingChild != nil), clock.now >= connection.deadline {
                throw ControlError.timeout
            }
            if let deadline = connection.commandDeadline, clock.now >= deadline { throw ControlError.timeout }
            var bytes = [UInt8](repeating: 0, count: 8192)
            let available = BackendUpdateWire.maximumQueuedBytes - connection.inbox.buffered.count
            guard available > 0 else { throw ControlError.protocolViolation }
            let received = Darwin.read(connection.fd, &bytes, min(bytes.count, available))
            if received == 0 { throw ControlError.disconnected }
            if received > 0 {
                try authenticate(connection.fd, process: connection.process, generation: connection.generation)
                try connection.inbox.append(Data(bytes.prefix(received)), at: clock.now)
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { throw system("read") }
            if connection.expectedClosingResponse != nil, !connection.inbox.buffered.isEmpty { throw ControlError.protocolViolation }
            while let envelope = try connection.inbox.next(at: clock.now) {
                try authenticate(connection.fd, process: connection.process, generation: connection.generation)
                try dispatchUpdate(envelope, connection: connection)
                guard connections[connection.generation] === connection else { return }
                if connection.readOnlyDrain { return }
                if connection.expectedClosingResponse != nil {
                    guard connection.inbox.buffered.isEmpty else { throw ControlError.protocolViolation }
                    break
                }
            }
            let outgoing = connection.outbox.bytes(maximum: BackendUpdateWire.maximumQueuedBytes)
            guard !outgoing.isEmpty else { return }
            try authenticate(connection.fd, process: connection.process, generation: connection.generation)
            let isResponse: Bool
            if connection.frameRemaining == nil {
                isResponse = try BackendUpdateWire.decode(Data(outgoing.dropFirst(4))).op.direction == nil
            } else { isResponse = connection.frameIsResponse }
            let written = outgoing.prefix(8192).withUnsafeBytes { Darwin.write(connection.fd, $0.baseAddress!, $0.count) }
            if written > 0 {
                try connection.outbox.didWrite(written)
                let remaining = (connection.frameRemaining ?? outgoing.count) - written
                connection.frameRemaining = remaining == 0 ? nil : remaining
                connection.frameIsResponse = isResponse
                if remaining == 0, isResponse {
                    guard let response = connection.outboundResponse else { throw ControlError.protocolViolation }
                    let closing = connection.expectedClosingResponse == response
                    if !closing { try authenticate(connection.fd, process: connection.process, generation: connection.generation) }
                    try connection.session!.responseWritten()
                    connection.outboundResponse = nil
                    if closing { try beginDrain(connection) }
                    else { try validateRoleMapping(connection) }
                    if response.op == .updateCapabilitiesACK {
                        onCapabilities?(try peer(connection), BackendUpdateWire.Capabilities(embeddedSelfupdate: 1, updateRequestsABI: 1))
                    }
                    guard connections[connection.generation] === connection else { return }
                    if let readiness = connection.pendingReadiness {
                        connection.pendingReadiness = nil
                        onReady?(readiness)
                    }
                    guard connections[connection.generation] === connection else { return }
                    onResponseWritten?(try peer(connection), response)
                }
            } else if written == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                throw ControlError.disconnected
            }
        } catch {
            connections.removeValue(forKey: connection.generation)
            let mapped: ControlError
            if error as? BackendUpdateWire.Violation == .timeout { mapped = .timeout }
            else { mapped = error as? ControlError ?? .protocolViolation }
            onFailure?(Failure(origin: .registered(process: connection.process, generation: connection.generation,
                                                   epoch: connection.epoch), error: mapped))
        }
    }

    private func validateRoleMapping(_ connection: Connection) throws {
        guard let role = connection.session?.role,
              !registrations.values.contains(where: { $0.generation != connection.generation && currentRole($0) == role }) else {
            throw ControlError.registration
        }
        registrations[connection.generation]?.role = role
    }

    private func dispatchUpdate(_ envelope: BackendUpdateWire.Envelope, connection: Connection) throws {
        guard var session = connection.session else { throw ControlError.registration }
        if envelope.op.direction == nil {
            try session.response(envelope, from: .child)
            connection.session = session
            connection.commandDeadline = nil
            try validateRoleMapping(connection)
            connection.deliveringResponse = envelope
            onResponse?(try peer(connection), envelope)
            connection.deliveringResponse = nil
            guard connection.drainPeer == nil || connection.readOnlyDrain else { throw ControlError.protocolViolation }
            return
        }
        try session.command(envelope, from: .child)
        connection.session = session
        connection.pendingChild = envelope
        connection.deadline = clock.now.advanced(by: timeout)
        if connection.stage == 0 {
            guard case let .hello(hello) = envelope.body, envelope.op == .hello else { throw ControlError.protocolViolation }
            connection.version = hello.version
            connection.commit = hello.commit
            connection.stage = 1
            try respond(.helloACK, to: envelope, process: connection.process, generation: connection.generation)
        } else if connection.stage == 1, !connection.gated {
            guard envelope.op == .activeReady else { throw ControlError.protocolViolation }
            try startupReady(envelope, connection: connection)
            connection.stage = 2
        } else if envelope.op == .updateCapabilities, !connection.capabilities,
                  (connection.stage == 2 || connection.gated && connection.stage == 1),
                  case .capabilities = envelope.body {
            connection.capabilities = true
            connection.stage = 2
            try respond(.updateCapabilitiesACK, to: envelope, process: connection.process, generation: connection.generation)
        } else {
            guard connection.capabilities, envelope.op != .updateCapabilities, let onCommand else { throw ControlError.protocolViolation }
            onCommand(try peer(connection), envelope)
        }
    }

    private func startupReady(_ envelope: BackendUpdateWire.Envelope, connection: Connection) throws {
        guard envelope.tx.isEmpty, case let .activeReady(ready) = envelope.body,
              ready.version == connection.version, ready.commit == connection.commit else { throw ControlError.protocolViolation }
        try respond(.activeReadyACK, to: envelope, process: connection.process, generation: connection.generation)
        connection.pendingReadiness = Readiness(process: connection.process, generation: connection.generation, port: ready.port,
                                                instanceId: ready.instanceId, version: ready.version, commit: ready.commit)
    }

    private func dispatch(_ bytes: Data, connection: Connection) throws {
        guard let endpoint else { throw ControlError.registration }
        let envelope = try BackendControlJSON.object(bytes)
        guard Set(envelope.keys) == ["v", "op", "epoch", "tx", "generation", "seq", "body"],
              BackendControlJSON.integer(envelope["v"]) == 1,
              envelope["epoch"] as? String == endpoint.epoch, envelope["tx"] as? String == "",
              BackendControlJSON.integer(envelope["generation"]) == connection.generation,
              BackendControlJSON.integer(envelope["seq"]) == UInt64(connection.stage + 1),
              let body = envelope["body"] as? [String: Any], let operation = envelope["op"] as? String else {
            throw ControlError.protocolViolation
        }
        let response: String
        var readiness: Readiness?
        if connection.stage == 0, operation == "HELLO" {
            guard Set(body.keys) == ["backend", "version", "commit", "controlProtocol"],
                  body["backend"] as? String == "zig", BackendControlJSON.integer(body["controlProtocol"]) == 1,
                  let version = body["version"] as? String, !version.isEmpty, version.unicodeScalars.count <= 128,
                  let commit = BackendControlJSON.commit(body["commit"]) else { throw ControlError.protocolViolation }
            connection.version = version
            connection.commit = commit
            response = "HELLO_ACK"
        } else if connection.stage == 1, operation == "ACTIVE_READY" {
            guard Set(body.keys) == ["port", "instanceId", "version", "commit"],
                  let port = BackendControlJSON.integer(body["port"]), port <= 65535,
                  let instanceId = body["instanceId"] as? String, instanceId.utf8.count == 36,
                  let uuid = UUID(uuidString: instanceId), uuid.uuidString.lowercased() == instanceId,
                  body["version"] as? String == connection.version,
                  let commit = BackendControlJSON.commit(body["commit"]), commit == connection.commit else {
                throw ControlError.protocolViolation
            }
            readiness = Readiness(process: connection.process, generation: connection.generation, port: UInt16(port),
                                  instanceId: instanceId, version: connection.version, commit: commit)
            response = "ACTIVE_READY_ACK"
        } else {
            throw ControlError.protocolViolation
        }
        let reply = try JSONSerialization.data(withJSONObject: ["v": 1, "op": response, "epoch": endpoint.epoch,
            "tx": "", "generation": connection.generation, "seq": connection.stage + 1, "body": [:]] as [String: Any])
        let length = UInt32(reply.count)
        connection.output = Data([UInt8((length >> 24) & 255), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255)]) + reply
        connection.deadline = clock.now.advanced(by: timeout)
        connection.stage += 1
        if let readiness { onReady?(readiness) }
    }
}

enum BackendControlJSON {
    static func object(_ bytes: Data) throws -> [String: Any] {
        guard !bytes.starts(with: [0xef, 0xbb, 0xbf]), String(data: bytes, encoding: .utf8) != nil,
              let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw BackendControlServer.ControlError.protocolViolation
        }
        var scanner = WireTokens(bytes: Array(bytes))
        try scanner.validate()
        return object
    }

    static func integer(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue >= 1, number.doubleValue <= 9_007_199_254_740_991,
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
        return number.uint64Value
    }

    static func commit(_ value: Any?) -> String?? {
        if value is NSNull { return .some(nil) }
        guard let oid = value as? String, [40, 64].contains(oid.utf8.count),
              oid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return .some(oid)
    }

    private struct WireTokens {
        let bytes: [UInt8]
        var offset = 0

        mutating func whitespace() {
            while offset < bytes.count, [9, 10, 13, 32].contains(bytes[offset]) { offset += 1 }
        }

        mutating func string() throws -> String {
            let start = offset
            offset += 1
            while offset < bytes.count {
                let byte = bytes[offset]
                offset += 1
                if byte == 92 { offset += 1 }
                else if byte == 34 {
                    guard let decoded = try JSONSerialization.jsonObject(with: Data(bytes[start..<offset]), options: .fragmentsAllowed) as? String else {
                        throw BackendControlServer.ControlError.protocolViolation
                    }
                    return decoded
                }
            }
            throw BackendControlServer.ControlError.protocolViolation
        }

        mutating func validate() throws {
            var objectKeys: [Set<String>?] = []
            var previousToken: UInt8?
            while offset < bytes.count {
                whitespace()
                guard offset < bytes.count else { return }
                let token = bytes[offset]
                switch token {
                case 123:
                    objectKeys.append(Set<String>())
                    offset += 1
                case 91:
                    objectKeys.append(nil)
                    offset += 1
                case 125, 93:
                    guard !objectKeys.isEmpty, previousToken != 44 else {
                        throw BackendControlServer.ControlError.protocolViolation
                    }
                    objectKeys.removeLast()
                    offset += 1
                case 34:
                    let decoded = try string()
                    whitespace()
                    if offset < bytes.count, bytes[offset] == 58 {
                        guard !objectKeys.isEmpty, var keys = objectKeys[objectKeys.count - 1], keys.insert(decoded).inserted else {
                            throw BackendControlServer.ControlError.protocolViolation
                        }
                        objectKeys[objectKeys.count - 1] = keys
                    }
                case 45, 48...57:
                    let start = offset
                    while offset < bytes.count, ![9, 10, 13, 32, 44, 93, 125].contains(bytes[offset]) { offset += 1 }
                    guard bytes[start..<offset].allSatisfy({ (48...57).contains($0) }) else {
                        throw BackendControlServer.ControlError.protocolViolation
                    }
                default:
                    offset += 1
                }
                previousToken = token
            }
        }
    }
}
