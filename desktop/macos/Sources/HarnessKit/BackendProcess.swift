import Foundation
import Darwin
import Observation

public enum BackendState: Equatable, Sendable {
    case stopped
    case starting
    case running(port: Int)
    /// Never became ready: missing binary, early exit, or no health response in time.
    case failed(String)
    /// Was running and the child died without us asking.
    case exited(String)
}

public enum EmailCodeDeliveryMode: Equatable, Sendable {
    case email
    case developmentConsole
}

private struct Failure: Error {
    let message: String
}

/// What to run for the backend. Both servers print the same listening line and read the same HARNESS_* variables.
public struct BackendLaunch: Sendable {
    public let executable: URL
    public let arguments: [String]
    public let directory: URL?
    /// Added on top of the fixed child environment.
    public let environment: [String: String]
    public let emailCodeDeliveryMode: EmailCodeDeliveryMode
    fileprivate var probesNativeStartup = false

    public init(executable: URL, arguments: [String], directory: URL?, environment: [String: String] = [:],
                emailCodeDeliveryMode: EmailCodeDeliveryMode = .email) {
        self.executable = executable
        self.arguments = arguments
        self.directory = directory
        self.environment = environment
        self.emailCodeDeliveryMode = emailCodeDeliveryMode
    }

    public static func zig(binary: URL, developmentConsoleCodes: Bool = false) -> BackendLaunch {
        var environment = ["HARNESS_EMBEDDED_PARENT_PID": String(ProcessInfo.processInfo.processIdentifier)]
        if developmentConsoleCodes { environment["NODE_ENV"] = "development" }
        var launch = BackendLaunch(executable: binary, arguments: ["serve"], directory: nil,
                                   environment: environment,
                                   emailCodeDeliveryMode: developmentConsoleCodes ? .developmentConsole : .email)
        launch.probesNativeStartup = true
        return launch
    }

    /// The TypeScript server: `bun src/main.ts serve` inside the `code/` directory.
    public static func bun(serverDir: URL, developmentConsoleCodes: Bool) throws -> BackendLaunch {
        let fileManager = FileManager.default
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        // A GUI launch has a short PATH, so the usual Homebrew locations are tried too.
        let candidates = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let bun = candidates.map({ URL(fileURLWithPath: $0).appendingPathComponent("bun") })
            .first(where: { fileManager.isExecutableFile(atPath: $0.path) })
        else {
            throw Failure(message: "Cannot find bun on PATH (tried \(path)). Install bun, or unset HARNESS_SERVER_DIR to use the Zig binary.")
        }
        guard fileManager.fileExists(atPath: serverDir.appendingPathComponent("src/main.ts").path) else {
            throw Failure(message: "HARNESS_SERVER_DIR \(serverDir.path) has no src/main.ts.")
        }
        guard fileManager.fileExists(atPath: serverDir.appendingPathComponent("node_modules").path) else {
            throw Failure(message: "\(serverDir.path) has no node_modules. Run `bun install` there.")
        }
        let environment = developmentConsoleCodes ? ["NODE_ENV": "development"] : [:]
        return BackendLaunch(executable: bun, arguments: ["src/main.ts", "serve"], directory: serverDir,
                             environment: environment,
                             emailCodeDeliveryMode: developmentConsoleCodes ? .developmentConsole : .email)
    }
}

/// Splits a byte stream into lines across arbitrary chunk boundaries.
private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private let maximumLineBytes: Int?
    private var discarding = false

    init(maximumLineBytes: Int?) { self.maximumLineBytes = maximumLineBytes }

    func feed(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var lines: [String] = []
        var start = data.startIndex
        while start < data.endIndex {
            let newline = data[start...].firstIndex(of: 10)
            let end = newline ?? data.endIndex
            if !discarding {
                if let maximumLineBytes, pending.count + data.distance(from: start, to: end) > maximumLineBytes {
                    pending.removeAll(keepingCapacity: true)
                    discarding = true
                    lines.append("backend output truncated: oversized line discarded")
                } else {
                    pending.append(contentsOf: data[start..<end])
                }
            }
            guard let newline else { break }
            if !discarding { lines.append(String(decoding: pending, as: UTF8.self)) }
            pending.removeAll(keepingCapacity: true)
            discarding = false
            start = data.index(after: newline)
        }
        return lines
    }

    func finish() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        defer { pending = Data(); discarding = false }
        return discarding || pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
    }
}

final class ProcessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let buffer: LineBuffer
    private var lines: [String] = []
    private var queueTruncated = false
    private var finished = false
    private var reachedEOF = false
    private let byteLimit: Int?
    private var receivedBytes = 0
    private var captured = Data()
    private(set) var exceededLimit = false

    init(pipe: Pipe, byteLimit: Int? = nil) throws {
        self.byteLimit = byteLimit
        buffer = LineBuffer(maximumLineBytes: byteLimit == nil ? 8192 : nil)
        handle = pipe.fileHandleForReading
        let flags = fcntl(handle.fileDescriptor, F_GETFL)
        guard flags != -1, fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw Failure(message: "cannot configure backend output (errno \(errno))")
        }
    }

    func capturedData() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    func readAvailable() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        readAvailableLocked()
        return reachedEOF || finished
    }

    func takeLines() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        defer { lines.removeAll(keepingCapacity: true); queueTruncated = false }
        return (queueTruncated ? ["backend output truncated: queued lines discarded"] : []) + lines
    }

    func finish() -> [String] {
        handle.readabilityHandler = nil
        lock.lock()
        defer { lock.unlock() }
        if !finished {
            readAvailableLocked()
            enqueue(buffer.finish())
            finished = true
            try? handle.close()
        }
        defer { lines.removeAll(); queueTruncated = false }
        return (queueTruncated ? ["backend output truncated: queued lines discarded"] : []) + lines
    }

    private func enqueue(_ incoming: [String]) {
        lines.append(contentsOf: incoming)
        if byteLimit == nil, lines.count > 256 {
            lines.removeFirst(lines.count - 256)
            queueTruncated = true
        }
    }

    private func readAvailableLocked() {
        guard !finished, !reachedEOF else { return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        for _ in 0..<32 {
            let count = bytes.withUnsafeMutableBytes { storage in
                Darwin.read(handle.fileDescriptor, storage.baseAddress, storage.count)
            }
            if count > 0 {
                if let byteLimit {
                    receivedBytes += count
                    if receivedBytes > byteLimit { exceededLimit = true }
                }
                if !exceededLimit {
                    let chunk = Data(bytes.prefix(count))
                    if byteLimit != nil { captured.append(chunk) }
                    enqueue(buffer.feed(chunk))
                }
            } else if count == 0 {
                reachedEOF = true
                enqueue(buffer.finish())
                return
            } else if errno != EINTR {
                return
            }
        }
    }
}

@MainActor @Observable
public final class BackendProcess {
    public static let maxLogLines = 2000
    public static let readyTimeout: TimeInterval = 10
    public static let stopGrace: TimeInterval = 8
    public static let forceStopGrace: TimeInterval = 2

    public private(set) var state: BackendState = .stopped
    public private(set) var terminationRequested = false
    public private(set) var lifecycleGeneration: UInt64 = 0
    public private(set) var log: [String] = []
    public private(set) var health: Health?
    public private(set) var pid: Int32?
    public private(set) var shutdownWarning: String?
    public private(set) var emailCodeDeliveryMode: EmailCodeDeliveryMode = .email
    public private(set) var emailCodeDeliveryFailureCount = 0
    public private(set) var emailCodeDeliveryFailureMessage: String?
    public let home: URL
    public var onReplacement: ((Int) -> Void)?

    @ObservationIgnored private let launchOverride: BackendLaunch?
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var launchLifecycleGeneration: UInt64 = 0
    @ObservationIgnored private var outputReaders: [ProcessOutput] = []
    @ObservationIgnored private var listeningPort: Int?
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var controlServer: BackendControlServer?
    @ObservationIgnored private var controlReadiness: BackendControlServer.Readiness?
    @ObservationIgnored private var controlFailure: String?

    @ObservationIgnored private var updateOwner: BackendUpdateOwner?
    @ObservationIgnored private var updateGuard: BackendRetainedInstallation.Guard?
    @ObservationIgnored private var shutdownTask: Task<Bool, Never>?

    private struct NativeMetadata {
        let version: String
        let commit: String?
        let captured: Data
        let full: BackendRetainedInstallation.Metadata?
    }

    /// HOME does not move the default data directory (it comes from the account database), so a scratch
    /// directory has to be asked for with HARNESS_HOME.
    public init(home: URL? = nil, launch: BackendLaunch? = nil) {
        let fromEnv = ProcessInfo.processInfo.environment["HARNESS_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        self.home = home ?? fromEnv.map { URL(fileURLWithPath: $0) } ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Harness")
        self.launchOverride = launch
    }

    @discardableResult
    public func beginTermination() -> UInt64 {
        terminationRequested = true
        lifecycleGeneration &+= 1
        return lifecycleGeneration
    }

    public func completeTermination(generation: UInt64, confirmed: Bool) {
        guard lifecycleGeneration == generation else { return }
        if !confirmed { terminationRequested = false }
    }

    private var mayLaunch: Bool {
        !terminationRequested && launchLifecycleGeneration == lifecycleGeneration
    }

    /// Returns once the state is `.running`, `.failed` or `.stopped`; never throws.
    public func start() async {
        guard !terminationRequested, process == nil, updateOwner == nil, shutdownTask == nil, updateGuard == nil, state != .starting else { return }
        generation &+= 1
        launchLifecycleGeneration = lifecycleGeneration
        let generation = generation
        var ownedProcess: Process?
        state = .starting
        health = nil
        listeningPort = nil
        stopping = false
        do {
            let launch = try resolveLaunch()
            emailCodeDeliveryMode = launch.emailCodeDeliveryMode
            let metadata = launch.probesNativeStartup ? try await probe(launch, generation: generation) : nil
            if launch.probesNativeStartup { try BackendUpdateColdStart.requireClear(home: home) }
            try Task.checkCancellation()
            guard mayLaunch, self.generation == generation, state == .starting, process == nil else {
                throw Failure(message: "startup interrupted")
            }
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            if let metadata, metadata.full != nil {
                try await startUpdateOwner(launch, metadata: metadata, generation: generation)
                return
            }
            let child = Process()
            child.executableURL = launch.executable
            child.arguments = launch.arguments
            child.currentDirectoryURL = launch.directory
            var environment = childEnvironment(launch.environment)
            if let metadata {
                let server = BackendControlServer()
                controlServer = server
                let endpoint = try server.start()
                environment["HARNESS_EMBEDDED_CONTROL_SOCKET"] = endpoint.path
                environment["HARNESS_EMBEDDED_CONTROL_EPOCH"] = endpoint.epoch
                environment["HARNESS_EMBEDDED_CONTROL_GENERATION"] = String(generation)
                environment["HARNESS_EMBEDDED_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
                server.onReady = { [weak self, weak server] readiness in
                    guard let self, let server, self.controlServer === server,
                          server.endpoint == endpoint, self.owns(child, generation: generation), self.mayLaunch,
                          readiness.process === child, readiness.generation == generation else { return }
                    guard readiness.version == metadata.version, readiness.commit == metadata.commit else {
                        self.controlFailed("private startup metadata differs from capability probe", child: child, generation: generation)
                        return
                    }
                    self.controlReadiness = readiness
                    self.listeningPort = Int(readiness.port)
                }
                server.onFailure = { [weak self, weak server] failure in
                    guard let self, let server, self.controlServer === server,
                          self.owns(child, generation: generation) else { return }
                    switch failure.origin {
                    case .unregisteredPeer(let epoch):
                        if epoch == endpoint.epoch { self.append(["unregistered private startup peer rejected"], updatesState: false) }
                    case .listener(let epoch):
                        if epoch == endpoint.epoch {
                            self.controlFailed("private startup listener failed: \(failure.error)", child: child, generation: generation)
                        }
                    case .registered(let registered, let registeredGeneration, let epoch):
                        if registered === child, registeredGeneration == generation, epoch == endpoint.epoch {
                            if self.reconcileExited(child, generation: generation) { return }
                            self.controlFailed("private startup channel failed: \(failure.error)", child: child, generation: generation)
                        }
                    }
                }
            }
            child.environment = environment
            child.standardInput = FileHandle.nullDevice
            let out = Pipe()
            let err = Pipe()
            child.standardOutput = out
            child.standardError = err
            ownedProcess = child
            try attach(out, child: child, generation: generation)
            try attach(err, child: child, generation: generation)
            child.terminationHandler = { [weak self] finished in
                Task { @MainActor in self?.didExit(finished, generation: generation) }
            }
            try child.run()
            process = child
            pid = child.processIdentifier
            try controlServer?.register(child, generation: generation)
            try await waitUntilReady(child: child, generation: generation)
        } catch {
            if self.generation == generation, updateOwner != nil {
                let reportFailure = mayLaunch && !stopping && shutdownTask == nil
                _ = await stopVerified()
                if self.generation == generation, reportFailure {
                    state = .failed((error as? Failure)?.message ?? error.localizedDescription)
                }
            } else {
                if self.generation == generation, updateOwner == nil, let held = updateGuard {
                    do { try held.release(); updateGuard = nil }
                    catch { recordShutdownWarning("native bootstrap guard cleanup failed: \(error)") }
                }
                fail((error as? Failure)?.message ?? error.localizedDescription, child: ownedProcess, generation: generation)
            }
        }
    }

    /// Blocks for at most `stopGrace` seconds, so it is safe to call from applicationWillTerminate.
    @discardableResult
    public func stop() -> Bool {
        guard updateOwner == nil, shutdownTask == nil, updateGuard == nil else {
            recordShutdownWarning("native owner requires verified asynchronous shutdown")
            return false
        }
        stopping = true
        shutdownWarning = nil
        guard let child = process else {
            state = .stopped
            stopping = false
            return true
        }
        if child.isRunning { child.terminate() }
        wait(for: child, seconds: Self.stopGrace)
        if child.isRunning {
            recordShutdownWarning("backend did not stop gracefully within \(Int(Self.stopGrace)) seconds; sending SIGKILL")
            if kill(child.processIdentifier, SIGKILL) != 0 && errno != ESRCH {
                recordShutdownWarning("could not send SIGKILL to backend (errno \(errno))")
                state = .failed(shutdownWarning ?? "backend shutdown failed")
                stopping = false
                return false
            }
            wait(for: child, seconds: Self.forceStopGrace)
        }
        guard !child.isRunning else {
            recordShutdownWarning("backend remained alive after SIGKILL")
            state = .failed(shutdownWarning ?? "backend shutdown failed")
            stopping = false
            return false
        }
        if child.terminationReason == .uncaughtSignal && child.terminationStatus != SIGKILL {
            recordShutdownWarning("backend exited on signal \(child.terminationStatus) during shutdown")
        } else if child.terminationStatus != 0 && shutdownWarning == nil {
            recordShutdownWarning("backend exited with status \(child.terminationStatus) during shutdown")
        }
        release(child)
        state = .stopped
        stopping = false
        return true
    }

    @discardableResult
    public func stopVerified() async -> Bool {
        if let shutdownTask { return await shutdownTask.value }
        guard let owner = updateOwner else { return stop() }
        stopping = true
        shutdownWarning = nil
        let task = Task { @MainActor [self] in
            let confirmed = await owner.stop()
            guard updateOwner === owner else { return false }
            guard confirmed else {
                recordShutdownWarning("native backend cleanup could not be verified; restart is blocked")
                state = .failed(shutdownWarning ?? "native backend cleanup failed")
                stopping = false
                return false
            }
            do { try updateGuard?.release() }
            catch {
                recordShutdownWarning("native backend guard could not be released: \(error)")
                state = .failed(shutdownWarning ?? "native backend guard failed")
                stopping = false
                return false
            }
            updateOwner = nil
            updateGuard = nil
            controlServer = nil
            process = nil
            pid = nil
            health = nil
            listeningPort = nil
            state = .stopped
            stopping = false
            return true
        }
        shutdownTask = task
        let confirmed = await task.value
        shutdownTask = nil
        return confirmed
    }

    private func startUpdateOwner(_ launch: BackendLaunch, metadata: NativeMetadata, generation: UInt64) async throws {
        guard let full = metadata.full else { throw Failure(message: "missing full native metadata") }
        let held = try BackendRetainedInstallation.Guard.acquire(home: home)
        updateGuard = held
        var selected = try BackendRetainedInstallation.selected(guard: held)
        if selected == nil {
            guard launch.executable.lastPathComponent == "harness" else {
                throw Failure(message: "full native bootstrap requires packaged harness resources")
            }
            _ = try BackendRetainedInstallation.bootstrap(resources: launch.executable.deletingLastPathComponent(),
                reference: "embedded-" + full.commit, capturedMetadata: metadata.captured,
                expectedMetadata: full, guard: held)
            selected = try BackendRetainedInstallation.selected(guard: held)
        }
        guard let selected else { throw Failure(message: "native current selection is absent") }
        let actual = try await probe(.zig(binary: selected.installation.executable), generation: generation)
        try selected.assertUnchanged()
        _ = try BackendRetainedInstallation.current(previous: selected)
        guard actual?.full == selected.installation.metadata else {
            throw Failure(message: "selected native executable differs from retained metadata")
        }
        try Task.checkCancellation()
        guard mayLaunch, self.generation == generation, state == .starting, process == nil else {
            throw Failure(message: "native owner startup interrupted")
        }
        let server = BackendControlServer()
        controlServer = server
        _ = try server.start()
        let owner = try BackendUpdateOwner(server: server, guard: held, previous: selected, launch: launch)
        updateOwner = owner
        owner.onReady = { [weak self, weak owner] readiness, health in
            guard let self, let owner, self.updateOwner === owner, self.generation == generation, self.mayLaunch, !self.stopping else { return }
            let replacement = self.health != nil
            self.pid = readiness.process.processIdentifier
            self.health = health
            self.listeningPort = Int(readiness.port)
            self.state = .running(port: Int(readiness.port))
            if replacement { self.onReplacement?(Int(readiness.port)) }
        }
        owner.onBlocked = { [weak self, weak owner] error in
            guard let self, let owner, self.updateOwner === owner, self.generation == generation, self.mayLaunch, !self.stopping else { return }
            self.state = .failed("native backend owner blocked: \(error)")
        }
        owner.onOutput = { [weak self, weak owner] output, serving in
            guard let self, let owner, self.updateOwner === owner, self.generation == generation else { return }
            self.append(output.lines, updatesState: serving && self.mayLaunch && !self.stopping)
        }
        try owner.start()
        let deadline = ContinuousClock.now.advanced(by: .seconds(Self.readyTimeout))
        while state == .starting {
            try Task.checkCancellation()
            guard mayLaunch, self.updateOwner === owner, self.generation == generation, !stopping else {
                throw Failure(message: "native owner startup interrupted")
            }
            guard ContinuousClock.now < deadline else { throw Failure(message: "native owner readiness timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .running = state else { throw Failure(message: "native owner failed before readiness") }
    }

    private func reconcileExited(_ child: Process, generation: UInt64) -> Bool {
        guard owns(child, generation: generation), !stopping else { return false }
        if child.isRunning {
            var information = siginfo_t()
            let outcome = waitid(P_PID, id_t(child.processIdentifier), &information, WEXITED | WNOHANG | WNOWAIT)
            guard (outcome == 0 && information.si_pid == child.processIdentifier) || !child.isRunning else { return false }
            wait(for: child, seconds: Self.forceStopGrace)
            guard !child.isRunning else { return false }
        }
        didExit(child, generation: generation)
        return true
    }

    private func controlFailed(_ message: String, child: Process, generation: UInt64) {
        guard owns(child, generation: generation), !stopping else { return }
        controlFailure = message
        if case .running = state {
            _ = stop()
            state = .failed(message)
        }
    }

    private func probe(_ launch: BackendLaunch, generation: UInt64) async throws -> NativeMetadata? {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("harness-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        let child = Process()
        defer {
            if !child.isRunning { try? FileManager.default.removeItem(at: scratch) }
        }
        let stdout = Pipe()
        let stderr = Pipe()
        let output = try ProcessOutput(pipe: stdout, byteLimit: 131072)
        let diagnostics = try ProcessOutput(pipe: stderr, byteLimit: 131072)
        child.executableURL = launch.executable
        child.arguments = ["version", "--json"]
        child.currentDirectoryURL = scratch
        var environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                           "HOME": scratch.path, "HARNESS_HOME": scratch.path]
        for marker in ["HARNESS_RUN_TOKEN", "SANDBOX_RUNTIME"] where ProcessInfo.processInfo.environment[marker] != nil {
            environment[marker] = "1"
        }
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = stdout
        child.standardError = stderr
        var lines: [String] = []
        var errors: [String] = []
        defer {
            if child.isRunning {
                if kill(child.processIdentifier, SIGKILL) != 0 && errno != ESRCH {
                    recordShutdownWarning("could not send SIGKILL to capability probe (errno \(errno))")
                }
                wait(for: child, seconds: Self.forceStopGrace)
            }
            lines.append(contentsOf: output.finish())
            errors.append(contentsOf: diagnostics.finish())
            if owns(child, generation: generation), !errors.isEmpty { append(errors, updatesState: false) }
            if !child.isRunning {
                if owns(child, generation: generation) { process = nil; pid = nil }
            }
        }
        guard mayLaunch else { throw Failure(message: "capability probe interrupted by termination") }
        try child.run()
        process = child
        pid = child.processIdentifier
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while child.isRunning {
            try Task.checkCancellation()
            guard mayLaunch, owns(child, generation: generation), state == .starting else {
                throw Failure(message: "capability probe interrupted")
            }
            _ = output.readAvailable()
            _ = diagnostics.readAvailable()
            lines.append(contentsOf: output.takeLines())
            errors.append(contentsOf: diagnostics.takeLines())
            guard !output.exceededLimit, !diagnostics.exceededLimit else {
                throw Failure(message: "capability probe output exceeded its limit")
            }
            guard ContinuousClock.now < deadline else { throw Failure(message: "capability probe timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
        guard mayLaunch, owns(child, generation: generation), state == .starting else {
            throw Failure(message: "capability probe interrupted")
        }
        lines.append(contentsOf: output.finish())
        errors.append(contentsOf: diagnostics.finish())
        guard !output.exceededLimit, !diagnostics.exceededLimit else {
            throw Failure(message: "capability probe output exceeded its limit")
        }
        let diagnostic = errors.joined(separator: "\n")
        if child.terminationReason == .exit, child.terminationStatus == 2,
           lines.isEmpty, errors.first == "unknown command: version",
           errors.dropFirst().count == 1, errors[1].hasPrefix("usage: harness "),
           !diagnostic.localizedCaseInsensitiveContains("sandbox") { return nil }
        guard child.terminationReason == .exit, child.terminationStatus == 0 else {
            throw Failure(message: "native capability probe failed (status \(child.terminationStatus))")
        }
        guard !diagnostic.localizedCaseInsensitiveContains("sandbox"),
              let metadata = try? BackendControlJSON.object(output.capturedData()),
              metadata["backend"] as? String == "zig",
              let version = metadata["version"] as? String, !version.isEmpty, version.unicodeScalars.count <= 128,
              let freshRuns = metadata["freshLinuxRuns"] as? NSNumber, CFGetTypeID(freshRuns) == CFBooleanGetTypeID(),
              metadata["commit"] != nil else {
            throw Failure(message: "invalid native capability metadata")
        }
        guard let commit = BackendControlJSON.commit(metadata["commit"]) else {
            throw Failure(message: "invalid native capability commit")
        }
        let hasFull = metadata["embeddedSelfupdate"] != nil || metadata["updateRequestsABI"] != nil
        let full = hasFull ? try BackendRetainedInstallation.Metadata(captured: output.capturedData()) : nil
        guard let advertised = metadata["controlProtocol"] else {
            if hasFull { throw Failure(message: "full native metadata requires control protocol") }
            return nil
        }
        guard let protocolNumber = advertised as? NSNumber, CFGetTypeID(protocolNumber) != CFBooleanGetTypeID(),
              protocolNumber.stringValue == "1" else {
            throw Failure(message: "unsupported native startup control protocol")
        }
        return NativeMetadata(version: version, commit: commit, captured: output.capturedData(), full: full)
    }

    private func recordShutdownWarning(_ warning: String) {
        shutdownWarning = warning
        append([warning])
    }

    private func wait(for child: Process, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while child.isRunning, Date() < deadline { usleep(20_000) }
    }

    private func resolveLaunch() throws -> BackendLaunch {
        if let launchOverride { return launchOverride }
        let fileManager = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        if let serverDir = environment["HARNESS_SERVER_DIR"], !serverDir.isEmpty {
            return try .bun(serverDir: URL(fileURLWithPath: serverDir), developmentConsoleCodes: true)
        }
        let fromEnv = environment["HARNESS_BIN"].flatMap { $0.isEmpty ? nil : $0 }
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("harness").path
        for path in [fromEnv, bundled].compactMap({ $0 }) where fileManager.isExecutableFile(atPath: path) {
            return .zig(binary: URL(fileURLWithPath: path))
        }
        throw Failure(message: """
            Cannot find the harness binary. Set HARNESS_BIN to its path \
            (tried: \(fromEnv ?? "HARNESS_BIN unset")), or place it at \
            Contents/Resources/harness inside the app bundle (tried: \(bundled ?? "no bundle resources")).
            """)
    }

    private func childEnvironment(_ extra: [String: String]) -> [String: String] {
        let parent = ProcessInfo.processInfo.environment
        // Built from scratch so HARNESS_RUN_TOKEN, SANDBOX_RUNTIME and any secrets in the parent never reach the child.
        return [
            "PATH": parent["PATH"] ?? "/usr/bin:/bin",
            "HOME": parent["HOME"] ?? NSHomeDirectory(),
        ].merging(extra) { _, new in new }.merging([
            "HARNESS_HOST": "127.0.0.1",
            "HARNESS_PORT": "0",
            "HARNESS_HOME": home.path,
        ]) { _, new in new }
    }

    private func attach(_ pipe: Pipe, child: Process, generation: UInt64) throws {
        let output = try ProcessOutput(pipe: pipe)
        outputReaders.append(output)
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            if output.readAvailable() { handle.readabilityHandler = nil }
            Task { @MainActor in
                guard let self, self.owns(child, generation: generation) else { return }
                self.append(output.takeLines(), updatesState: self.mayLaunch && !self.stopping)
            }
        }
    }

    private func append(_ lines: [String], updatesState: Bool = true) {
        if updatesState {
            for line in lines where listeningPort == nil && controlServer == nil && updateOwner == nil {
                if let range = line.range(of: "listening on http://127.0.0.1:") {
                    listeningPort = Int(line[range.upperBound...].prefix(while: \.isNumber))
                }
            }
            for line in lines where line == "email code delivery failed" {
                emailCodeDeliveryFailureCount += 1
                emailCodeDeliveryFailureMessage = "Email code delivery failed. Configure SMTP and retry. For first administrator setup, use harness enroll."
            }
        }
        let visibleLines = lines.map { line in
            if emailCodeDeliveryMode != .developmentConsole, line.hasPrefix("email code for ") {
                return "email sign-in code hidden outside development console mode"
            }
            return line
        }
        log.append(contentsOf: visibleLines)
        if log.count > Self.maxLogLines { log.removeFirst(log.count - Self.maxLogLines) }
    }

    private func waitUntilReady(child: Process, generation: UInt64) async throws {
        let deadline = Date().addingTimeInterval(Self.readyTimeout)
        while listeningPort == nil {
            try ensureStarting(child: child, generation: generation)
            if Date() > deadline {
                throw Failure(message: controlServer == nil
                              ? "harness did not print its listening address within \(Int(Self.readyTimeout)) s"
                              : "harness did not authenticate private startup readiness within \(Int(Self.readyTimeout)) s")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let client = APIClient(port: listeningPort ?? 0)
        while true {
            try ensureStarting(child: child, generation: generation)
            if let health = try? await client.health(), health.ok {
                try ensureStarting(child: child, generation: generation)
                if let readiness = controlReadiness {
                    guard health.instanceId == readiness.instanceId, health.version == readiness.version else {
                        throw Failure(message: "HTTP health differs from authenticated private startup metadata")
                    }
                }
                self.health = health
                state = .running(port: listeningPort ?? 0)
                return
            }
            if Date() > deadline { throw Failure(message: "harness did not answer /api/health within \(Int(Self.readyTimeout)) s") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func owns(_ child: Process, generation: UInt64) -> Bool {
        self.generation == generation && process === child
    }

    private func ensureStarting(child: Process, generation: UInt64) throws {
        try Task.checkCancellation()
        if let controlFailure { throw Failure(message: controlFailure) }
        guard mayLaunch, owns(child, generation: generation), state == .starting, child.isRunning else {
            throw Failure(message: "startup interrupted")
        }
    }

    private func release(_ child: Process) {
        if process === child {
            controlServer?.retire(child, generation: generation)
            controlServer?.shutdown()
            controlServer = nil
            controlReadiness = nil
            controlFailure = nil
        }
        for output in outputReaders { append(output.finish(), updatesState: false) }
        outputReaders.removeAll()
        child.terminationHandler = nil
        process = nil
        pid = nil
        listeningPort = nil
        health = nil
    }

    private func fail(_ message: String, child: Process?, generation: UInt64) {
        guard self.generation == generation, state == .starting else { return }
        if let child {
            guard process == nil || process === child else { return }
            if child.isRunning {
                if kill(child.processIdentifier, SIGKILL) != 0 && errno != ESRCH {
                    recordShutdownWarning("could not send SIGKILL to backend (errno \(errno))")
                }
                wait(for: child, seconds: Self.forceStopGrace)
            }
            if child.isRunning {
                recordShutdownWarning("backend remained alive after failed startup cleanup")
            } else {
                release(child)
            }
        }
        if process == nil {
            controlServer?.shutdown()
            controlServer = nil
            controlReadiness = nil
            controlFailure = nil
        }
        state = .failed(message)
    }

    private func didExit(_ finished: Process, generation: UInt64) {
        guard owns(finished, generation: generation), !stopping else { return }
        let previousState = state
        release(finished)
        if case .failed = previousState { return }
        let how = finished.terminationReason == .uncaughtSignal
            ? "was killed by signal \(finished.terminationStatus)"
            : "exited with status \(finished.terminationStatus)"
        state = previousState == .starting ? .failed("harness \(how) before it was ready") : .exited("harness \(how)")
    }
}
