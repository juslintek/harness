import Darwin
import Foundation

@MainActor
final class BackendUpdateChildren {
    enum Failure: Error, Equatable {
        case identity, release, generation, unexpectedExit, cleanupUncertain
    }

    enum Mode {
        case initialPrevious, coordinator, candidate, rollbackPrevious

        var role: BackendUpdateWire.Role {
            switch self {
            case .initialPrevious, .rollbackPrevious: .previous
            case .coordinator: .coordinator
            case .candidate: .candidate
            }
        }

        var arguments: [String] {
            switch self {
            case .initialPrevious: ["embedded-update", "serve"]
            case .coordinator: ["embedded-update", "coordinator"]
            case .candidate, .rollbackPrevious: ["embedded-update", "standby"]
            }
        }
    }

    struct Exit {
        let process: Process
        let generation: UInt64
        let epoch: String
        let role: BackendUpdateWire.Role?
        let status: Int32
        let expected: Bool
    }

    struct Output {
        let process: Process
        let generation: UInt64
        let epoch: String
        let role: BackendUpdateWire.Role?
        let lines: [String]
    }

    struct Pending {
        let process: Process
        let generation: UInt64
        let epoch: String
    }

    var pending: [Pending] {
        children.values.filter { !$0.reaped || !$0.outputDrained }.map {
            Pending(process: $0.process, generation: $0.generation, epoch: $0.epoch)
        }
    }

    var owned: [Pending] {
        children.values.map { Pending(process: $0.process, generation: $0.generation, epoch: $0.epoch) }
    }

    struct Reaped {
        let process: Process
        let generation: UInt64
        let epoch: String
        let processGroupGone: Bool
        let outputDrained: Bool
        let descendantsVerified = false
    }

    struct ShutdownProof {
        let process: Process
        let generation: UInt64
        let epoch: String
        let processGroupGone: Bool
        let outputDrained: Bool
    }

    private struct ExecutablePin: Equatable {
        let identity: BackendRetainedInstallation.Identity
        let mode: mode_t
        let owner: uid_t
        let links: nlink_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ status: stat) {
            identity = BackendRetainedInstallation.Identity(status)
            mode = status.st_mode
            owner = status.st_uid
            links = status.st_nlink
            size = status.st_size
            modifiedSeconds = status.st_mtimespec.tv_sec
            modifiedNanoseconds = status.st_mtimespec.tv_nsec
            changedSeconds = status.st_ctimespec.tv_sec
            changedNanoseconds = status.st_ctimespec.tv_nsec
        }
    }

    final class OwnedDescriptors {
        private var descriptors: [Int32]

        init(_ descriptors: [Int32]) {
            self.descriptors = descriptors
        }

        func close() {
            let owned = descriptors
            descriptors.removeAll()
            for descriptor in owned { Darwin.close(descriptor) }
        }

        deinit { for descriptor in descriptors { Darwin.close(descriptor) } }
    }

    private final class Child {
        let process: Process
        let generation: UInt64
        let epoch: String
        var expectedExit = false
        var reaped = false
        var outputDrained = false
        var verifiedProcessGroup: pid_t?
        var identity: BackendUpdateWire.Participant?
        let descriptors: OwnedDescriptors
        var outputs: [ProcessOutput] = []
        var polling: Task<Void, Never>?

        init(process: Process, generation: UInt64, epoch: String, descriptors: OwnedDescriptors) {
            self.process = process
            self.generation = generation
            self.epoch = epoch
            self.descriptors = descriptors
        }

    }

    private let server: BackendControlServer
    private let home: URL
    private let homeIdentity: BackendRetainedInstallation.Identity?
    private let launch: BackendLaunch
    private var children: [UInt64: Child] = [:]
    private var usedGenerations: Set<UInt64> = []
    var onExit: ((Exit) -> Void)?
    var onOutput: ((Output) -> Void)?
    var currentRole: ((Process, UInt64, String) -> BackendUpdateWire.Role?)?
    private var boundPort: UInt16?

    func freezeBoundPort(_ port: UInt16) throws {
        guard port > 0, boundPort == nil || boundPort == port else { throw Failure.identity }
        boundPort = port
    }

    init(server: BackendControlServer, home: URL, launch: BackendLaunch) {
        self.server = server
        self.home = home
        var status = stat()
        homeIdentity = lstat(home.path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR
            && status.st_uid == geteuid() && status.st_mode & 0o022 == 0
            ? BackendRetainedInstallation.Identity(status) : nil
        self.launch = launch
    }

    @discardableResult
    func launch(installation: BackendRetainedInstallation.Installation, release: BackendUpdateWire.Release,
                mode: Mode, generation: UInt64) throws -> Process {
        guard generation > 0, generation <= BackendUpdateWire.maximumInteger,
              !usedGenerations.contains(generation), let endpoint = server.endpoint else { throw Failure.generation }
        let descriptors = OwnedDescriptors(try validate(installation, release: release))
        let process = Process()
        process.executableURL = installation.executable
        process.arguments = mode.arguments
        process.currentDirectoryURL = home
        let parent = ProcessInfo.processInfo.environment
        process.environment = ["PATH": parent["PATH"] ?? "/usr/bin:/bin", "HOME": parent["HOME"] ?? NSHomeDirectory()]
            .merging(launch.environment.filter {
                ["HARNESS_ORIGIN", "HARNESS_TRUST_PROXY", "NODE_ENV"].contains($0.key)
                    && ($0.key != "NODE_ENV" || $0.value == "development")
            }) { _, value in value }
            .merging(["HARNESS_HOME": home.path, "HARNESS_HOST": "127.0.0.1", "HARNESS_PORT": String(boundPort ?? 0),
                      "HARNESS_EMBEDDED_CONTROL_SOCKET": endpoint.path,
                      "HARNESS_EMBEDDED_CONTROL_EPOCH": endpoint.epoch,
                      "HARNESS_EMBEDDED_CONTROL_GENERATION": String(generation),
                      "HARNESS_EMBEDDED_PARENT_PID": String(ProcessInfo.processInfo.processIdentifier)]) { _, value in value }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let child = Child(process: process, generation: generation, epoch: endpoint.epoch,
                          descriptors: descriptors)
        child.outputs = try [ProcessOutput(pipe: stdout), ProcessOutput(pipe: stderr)]
        process.terminationHandler = { [weak self] process in
            Task { @MainActor in self?.terminated(process, generation: generation, epoch: endpoint.epoch) }
        }
        try process.run()
        children[generation] = child
        usedGenerations.insert(generation)
        child.polling = Task { [weak self, weak child] in
            while !Task.isCancelled, let child, !child.reaped {
                self?.drainOutput(child)
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
        }
        do {
            try server.register(process, generation: generation, role: mode.role, gated: mode != .initialPrevious)
            child.identity = try server.participant(process: process, generation: generation)
        } catch {
            child.expectedExit = true
            if process.isRunning { process.terminate() }
            throw error
        }
        return process
    }

    func participant(process: Process, generation: UInt64) throws -> BackendUpdateWire.Participant {
        let child = try owned(process, generation: generation)
        guard !child.reaped else { throw Failure.identity }
        let participant = try server.participant(process: process, generation: generation)
        child.identity = participant
        if getpgid(process.processIdentifier) == process.processIdentifier {
            _ = try server.participant(process: process, generation: generation)
            child.verifiedProcessGroup = process.processIdentifier
        }
        return participant
    }

    func expectExit(process: Process, generation: UInt64, epoch: String) throws {
        let child = try owned(process, generation: generation)
        guard child.epoch == epoch, !child.reaped else { throw Failure.identity }
        _ = try server.participant(process: process, generation: generation)
        child.expectedExit = true
    }

    func terminateAndReap(process: Process, generation: UInt64, epoch: String,
                          timeout: Duration = .seconds(2)) async throws -> Reaped {
        let child = try owned(process, generation: generation)
        guard child.epoch == epoch else { throw Failure.identity }
        let proof = try await collect(child, timeout: timeout, captureGroupForShutdown: false)
        guard child.expectedExit else { throw Failure.unexpectedExit }
        return Reaped(process: process, generation: generation, epoch: epoch,
                      processGroupGone: proof.processGroupGone, outputDrained: proof.outputDrained)
    }

    func shutdownAndReap(process: Process, generation: UInt64, epoch: String,
                         timeout: Duration = .seconds(2)) async throws -> ShutdownProof {
        let child = try owned(process, generation: generation)
        guard child.epoch == epoch else { throw Failure.identity }
        return try await collect(child, timeout: timeout, captureGroupForShutdown: true)
    }

    private func collect(_ child: Child, timeout: Duration, captureGroupForShutdown: Bool) async throws -> ShutdownProof {
        let process = child.process
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var identityFailure: Error?
        if process.isRunning {
            do {
                guard let identity = child.identity else { throw Failure.identity }
                try server.validateChildForShutdown(process: process, expected: identity)
                if captureGroupForShutdown, getpgid(process.processIdentifier) == process.processIdentifier {
                    try server.validateChildForShutdown(process: process, expected: identity)
                    child.verifiedProcessGroup = process.processIdentifier
                }
                if process.isRunning {
                    child.expectedExit = true
                    process.terminate()
                }
            } catch {
                identityFailure = error
            }
        }
        while process.isRunning {
            if ContinuousClock.now >= deadline { throw identityFailure ?? Failure.cleanupUncertain }
            try await Task.sleep(for: .milliseconds(5))
        }
        process.waitUntilExit()
        terminated(process, generation: child.generation, epoch: child.epoch)
        guard child.reaped else { throw Failure.cleanupUncertain }
        while !child.outputDrained {
            drainOutput(child)
            if child.outputDrained { break }
            guard ContinuousClock.now < deadline else { throw Failure.cleanupUncertain }
            try await Task.sleep(for: .milliseconds(5))
        }
        let groupGone: Bool
        if let processGroup = child.verifiedProcessGroup {
            errno = 0
            groupGone = kill(-processGroup, 0) == -1 && errno == ESRCH
        } else {
            groupGone = false
        }
        return ShutdownProof(process: process, generation: child.generation, epoch: child.epoch,
                             processGroupGone: groupGone, outputDrained: child.outputDrained)
    }

    func releaseReaped(process: Process, generation: UInt64, epoch: String) throws {
        let child = try owned(process, generation: generation)
        guard child.epoch == epoch, child.reaped, !process.isRunning, child.outputDrained,
              !server.isRegistered(process: process, generation: generation, epoch: epoch),
              let processGroup = child.verifiedProcessGroup else { throw Failure.cleanupUncertain }
        errno = 0
        guard kill(-processGroup, 0) == -1, errno == ESRCH else { throw Failure.cleanupUncertain }
        child.descriptors.close()
        children.removeValue(forKey: generation)
    }

    private func owned(_ process: Process, generation: UInt64) throws -> Child {
        guard let child = children[generation], child.process === process else { throw Failure.identity }
        return child
    }

    private func terminated(_ process: Process, generation: UInt64, epoch: String) {
        guard let child = children[generation], child.process === process, child.epoch == epoch,
              !child.reaped, !process.isRunning else { return }
        process.waitUntilExit()
        child.reaped = true
        child.polling?.cancel()
        child.polling = nil
        drainOutput(child)
        let role = currentRole?(process, generation, epoch)
        onExit?(Exit(process: process, generation: generation, epoch: epoch, role: role,
                     status: process.terminationStatus, expected: child.expectedExit))
    }

    private func drainOutput(_ child: Child) {
        guard !child.outputDrained else { return }
        let reachedEOF = child.outputs.map { output in
            let reachedEOF = output.readAvailable()
            let lines = output.takeLines()
            if !lines.isEmpty, children[child.generation] === child {
                onOutput?(Output(process: child.process, generation: child.generation, epoch: child.epoch,
                                 role: currentRole?(child.process, child.generation, child.epoch), lines: lines))
            }
            return reachedEOF
        }
        guard reachedEOF.count == 2, reachedEOF.allSatisfy({ $0 }) else { return }
        child.outputDrained = true
        for output in child.outputs { _ = output.finish() }
        child.outputs.removeAll()
    }

    private func validate(_ installation: BackendRetainedInstallation.Installation,
                          release: BackendUpdateWire.Release) throws -> [Int32] {
        let reference = release.ref
        guard !reference.isEmpty, reference.utf8.count <= 255,
              reference.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }),
              reference != ".", reference != "..", reference == installation.reference,
              release.version == installation.metadata.version, release.commit == installation.metadata.commit,
              installation.metadata.supportsEmbeddedSelfupdate,
              installation.directory.path.utf8.elementsEqual(home.appendingPathComponent("bin/" + reference).path.utf8),
              installation.executable.path.utf8.elementsEqual(installation.directory.appendingPathComponent("bin/harness").path.utf8) else { throw Failure.release }
        var descriptors: [Int32] = []
        var succeeded = false
        defer { if !succeeded { for descriptor in descriptors { close(descriptor) } } }
        func openDirectory(_ parent: Int32?, _ name: String) throws -> Int32 {
            let descriptor = parent.map { openat($0, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                ?? open(name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure.identity }
            descriptors.append(descriptor)
            var status = stat()
            guard fstat(descriptor, &status) == 0, status.st_uid == geteuid(), status.st_mode & 0o022 == 0 else { throw Failure.identity }
            return descriptor
        }
        let homeFD = try openDirectory(nil, home.path)
        var homeStatus = stat()
        guard fstat(homeFD, &homeStatus) == 0,
              homeIdentity == BackendRetainedInstallation.Identity(homeStatus) else { throw Failure.identity }
        let binFD = try openDirectory(homeFD, "bin")
        let releaseFD = try openDirectory(binFD, reference)
        var status = stat()
        guard fstat(releaseFD, &status) == 0,
              BackendRetainedInstallation.Identity(status) == installation.directoryIdentity,
              String(installation.directoryIdentity.device) == release.directoryId.device,
              String(installation.directoryIdentity.inode) == release.directoryId.inode else { throw Failure.identity }
        let executableBinFD = try openDirectory(releaseFD, "bin")
        let executableFD = openat(executableBinFD, "harness", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard executableFD >= 0 else { throw Failure.identity }
        descriptors.append(executableFD)
        guard fstat(executableFD, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == geteuid(), status.st_nlink == 1, status.st_mode & 0o7022 == 0,
              status.st_mode & 0o100 != 0 else { throw Failure.identity }
        let pinned = ExecutablePin(status)
        let metadataFD = openat(releaseFD, "version.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard metadataFD >= 0 else { throw Failure.identity }
        descriptors.append(metadataFD)
        var metadataStatus = stat()
        guard fstat(metadataFD, &metadataStatus) == 0, metadataStatus.st_mode & S_IFMT == S_IFREG,
              metadataStatus.st_uid == geteuid(), metadataStatus.st_mode & 0o7777 == 0o600,
              metadataStatus.st_size <= 131_072 else { throw Failure.release }
        let metadataPin = ExecutablePin(metadataStatus)
        var bytes = [UInt8](repeating: 0, count: 131_073)
        let count = read(metadataFD, &bytes, bytes.count)
        guard count >= 0, count <= 131_072,
              try BackendRetainedInstallation.Metadata(captured: Data(bytes.prefix(count))) == installation.metadata,
              fstat(executableFD, &status) == 0, ExecutablePin(status) == pinned,
              fstatat(executableBinFD, "harness", &status, AT_SYMLINK_NOFOLLOW) == 0,
              ExecutablePin(status) == pinned,
              fstat(metadataFD, &metadataStatus) == 0, ExecutablePin(metadataStatus) == metadataPin,
              fstatat(releaseFD, "version.json", &metadataStatus, AT_SYMLINK_NOFOLLOW) == 0,
              ExecutablePin(metadataStatus) == metadataPin,
              fstatat(binFD, reference, &status, AT_SYMLINK_NOFOLLOW) == 0,
              BackendRetainedInstallation.Identity(status) == installation.directoryIdentity else { throw Failure.identity }
        succeeded = true
        return descriptors
    }
}
