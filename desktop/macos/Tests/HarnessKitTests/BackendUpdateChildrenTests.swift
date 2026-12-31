import Darwin
import Foundation
import XCTest
@testable import HarnessKit

final class BackendUpdateChildrenTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let home: URL
        let installation: BackendRetainedInstallation.Installation
        let release: BackendUpdateWire.Release
        let server = BackendControlServer()
        let children: BackendUpdateChildren

        init(exits: Bool = false, holdsOutput: Bool = false) throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let directory = home.appendingPathComponent("bin/native-v1")
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("bin"), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let executable = directory.appendingPathComponent("bin/harness")
            let source = home.appendingPathComponent("fixture.c")
            let program = """
            #include <stdio.h>
            #include <stdlib.h>
            #include <unistd.h>
            #include <signal.h>
            extern char **environ;
            int main(int argc, char **argv) {
                setpgid(0, 0);
                char path[4096];
                snprintf(path, sizeof(path), "%s/arguments", getenv("HARNESS_HOME"));
                FILE *arguments = fopen(path, "w");
                for (int i = 1; i < argc; i++) fprintf(arguments, "%s\\n", argv[i]);
                fclose(arguments);
                snprintf(path, sizeof(path), "%s/environment", getenv("HARNESS_HOME"));
                FILE *environment = fopen(path, "w");
                for (char **entry = environ; *entry; entry++) fprintf(environment, "%s\\n", *entry);
                fclose(environment);
                \(holdsOutput ? """
                void (*previous_term)(int) = signal(SIGTERM, SIG_IGN);
                if (previous_term == SIG_ERR) return 7;
                pid_t descendant = fork();
                if (descendant < 0) return 8;
                if (descendant == 0) {
                    usleep(700000);
                    _exit(0);
                }
                signal(SIGTERM, previous_term);
                FILE *ready = fopen("descendant-ready", "w");
                if (!ready) return 9;
                fclose(ready);
                """ : "")
                \(exits ? "usleep(200000); return 7;" : "for (;;) pause();")
            }
            """
            try Data(program.utf8).write(to: source)
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
            compiler.arguments = [source.path, "-o", executable.path]
            compiler.standardOutput = FileHandle.nullDevice
            compiler.standardError = FileHandle.nullDevice
            try compiler.run()
            compiler.waitUntilExit()
            XCTAssertEqual(compiler.terminationStatus, 0)
            XCTAssertEqual(chmod(executable.path, 0o700), 0)
            let metadataBytes = Data("{\"backend\":\"zig\",\"version\":\"test-v1\",\"commit\":\"\(String(repeating: "a", count: 40))\",\"freshLinuxRuns\":true,\"controlProtocol\":1,\"embeddedSelfupdate\":1,\"updateRequestsABI\":1}".utf8)
            let metadataURL = directory.appendingPathComponent("version.json")
            try metadataBytes.write(to: metadataURL)
            XCTAssertEqual(chmod(metadataURL.path, 0o600), 0)
            var status = stat()
            XCTAssertEqual(lstat(directory.path, &status), 0)
            let identity = BackendRetainedInstallation.Identity(status)
            let metadata = try BackendRetainedInstallation.Metadata(captured: metadataBytes)
            installation = .init(reference: "native-v1", directory: directory, executable: executable,
                                 metadata: metadata, directoryIdentity: identity, reused: true)
            release = .init(ref: "native-v1", version: metadata.version, commit: metadata.commit,
                            directoryId: .init(device: String(identity.device), inode: String(identity.inode)))
            _ = try server.start()
            children = BackendUpdateChildren(server: server, home: home,
                                            launch: BackendLaunch(executable: URL(fileURLWithPath: "/untrusted"),
                                                                  arguments: ["ignored"], directory: nil,
                                                                  environment: ["HARNESS_TEST_SECRET": "secret", "HARNESS_HOME": "/wrong",
                                                                                "HARNESS_EMBEDDED_CONTROL_GENERATION": "100", "NODE_ENV": "development"]))
        }

        func dispose() {
            server.shutdown()
            try? FileManager.default.removeItem(at: home)
        }
    }

    @MainActor
    func testFixedModesHaveOnlyPrivateArguments() {
        XCTAssertEqual(BackendUpdateChildren.Mode.initialPrevious.arguments, ["embedded-update", "serve"])
        XCTAssertEqual(BackendUpdateChildren.Mode.coordinator.arguments, ["embedded-update", "coordinator"])
        XCTAssertEqual(BackendUpdateChildren.Mode.candidate.arguments, ["embedded-update", "standby"])
        XCTAssertEqual(BackendUpdateChildren.Mode.rollbackPrevious.arguments, ["embedded-update", "standby"])
    }

    @MainActor
    func testFixedLaunchEnvironmentParticipantAndReap() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let process = try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                 mode: .initialPrevious, generation: 1)
        try fixture.children.freezeBoundPort(4100)
        try fixture.children.freezeBoundPort(4100)
        XCTAssertThrowsError(try fixture.children.freezeBoundPort(4200))
        XCTAssertThrowsError(try fixture.children.freezeBoundPort(0))
        let participant = try fixture.children.participant(process: process, generation: 1)
        XCTAssertEqual(participant.pid, UInt32(process.processIdentifier))
        XCTAssertEqual(participant.uid, geteuid())
        XCTAssertEqual(participant.auditToken.count, 8)
        XCTAssertLessThanOrEqual(participant.birthMicroseconds, 999_999)
        XCTAssertEqual(participant.role, .previous)
        XCTAssertThrowsError(try fixture.children.participant(process: process, generation: 2))
        XCTAssertThrowsError(try fixture.server.participant(process: Process(), generation: 1))
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("environment").path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let arguments = try String(contentsOf: fixture.home.appendingPathComponent("arguments"), encoding: .utf8)
        XCTAssertEqual(arguments, "embedded-update\nserve\n")
        let environment = try String(contentsOf: fixture.home.appendingPathComponent("environment"), encoding: .utf8)
        XCTAssertTrue(environment.contains("HARNESS_HOME=\(fixture.home.path)\n"))
        XCTAssertTrue(environment.contains("HARNESS_EMBEDDED_CONTROL_GENERATION=1\n"))
        XCTAssertFalse(environment.contains("HARNESS_TEST_SECRET="))
        var events: [BackendUpdateChildren.Exit] = []
        fixture.children.onExit = { events.append($0) }
        XCTAssertThrowsError(try fixture.children.expectExit(process: process, generation: 1, epoch: "stale"))
        let epoch = try XCTUnwrap(fixture.server.endpoint).epoch
        let reaped = try await fixture.children.terminateAndReap(process: process, generation: 1, epoch: epoch)
        XCTAssertTrue(reaped.process === process)
        XCTAssertTrue(reaped.outputDrained)
        XCTAssertFalse(reaped.descendantsVerified)
        XCTAssertTrue(reaped.processGroupGone)
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].expected)
        _ = try await fixture.children.terminateAndReap(process: process, generation: 1, epoch: epoch)
        XCTAssertEqual(events.count, 1)
        XCTAssertThrowsError(try fixture.children.participant(process: process, generation: 1))
        XCTAssertThrowsError(try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                        mode: .initialPrevious, generation: 1))
    }

    @MainActor
    func testReleaseDirectoryAndMetadataMismatchCannotLaunch() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let wrongRelease = BackendUpdateWire.Release(ref: "../native-v1", version: fixture.release.version,
                                                     commit: fixture.release.commit, directoryId: fixture.release.directoryId)
        XCTAssertThrowsError(try fixture.children.launch(installation: fixture.installation, release: wrongRelease,
                                                        mode: .candidate, generation: 1))
        let wrongIdentity = BackendUpdateWire.Release(ref: fixture.release.ref, version: fixture.release.version,
                                                      commit: fixture.release.commit, directoryId: .init(device: "0", inode: "0"))
        XCTAssertThrowsError(try fixture.children.launch(installation: fixture.installation, release: wrongIdentity,
                                                        mode: .candidate, generation: 1))
        XCTAssertEqual(chmod(fixture.installation.executable.path, 0o777), 0)
        XCTAssertThrowsError(try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                        mode: .candidate, generation: 1))
        XCTAssertEqual(chmod(fixture.installation.executable.path, 0o700), 0)
        try Data("{}".utf8).write(to: fixture.installation.directory.appendingPathComponent("version.json"))
        XCTAssertThrowsError(try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                        mode: .candidate, generation: 1))
    }

    @MainActor
    func testUnexpectedRuntimeExitIsRejectedAndCallbackIsExact() async throws {
        let fixture = try Fixture(exits: true)
        defer { fixture.dispose() }
        var events: [BackendUpdateChildren.Exit] = []
        fixture.children.onExit = { events.append($0) }
        fixture.children.currentRole = { _, generation, _ in generation == 9 ? .previous : nil }
        let process = try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                 mode: .coordinator, generation: 9)
        let epoch = try XCTUnwrap(fixture.server.endpoint).epoch
        for _ in 0..<200 where events.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].process === process)
        XCTAssertEqual(events[0].generation, 9)
        XCTAssertEqual(events[0].epoch, epoch)
        XCTAssertEqual(events[0].role, .previous)
        XCTAssertEqual(events[0].status, 7)
        XCTAssertFalse(events[0].expected)
        do {
            _ = try await fixture.children.terminateAndReap(process: process, generation: 9, epoch: epoch)
            XCTFail("unexpected exit accepted")
        } catch { XCTAssertEqual(error as? BackendUpdateChildren.Failure, .unexpectedExit) }
    }
    @MainActor
    func testCancelledReapRetainsExactChildForLaterConfirmation() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let process = try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                 mode: .candidate, generation: 3)
        _ = try fixture.children.participant(process: process, generation: 3)
        let epoch = try XCTUnwrap(fixture.server.endpoint).epoch
        let cancellation = Task { @MainActor in
            try await fixture.children.terminateAndReap(process: process, generation: 3, epoch: epoch)
        }
        cancellation.cancel()
        _ = try? await cancellation.value
        let confirmed = try await fixture.children.terminateAndReap(process: process, generation: 3, epoch: epoch)
        XCTAssertTrue(confirmed.process === process)
        XCTAssertFalse(process.isRunning)
    }

    @MainActor
    func testMissingLiveGroupProofRemainsUnverified() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let process = try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                 mode: .initialPrevious, generation: 4)
        let reaped = try await fixture.children.terminateAndReap(process: process, generation: 4,
                                                               epoch: try XCTUnwrap(fixture.server.endpoint).epoch)
        XCTAssertFalse(reaped.processGroupGone)
        fixture.server.retire(process, generation: 4)
        XCTAssertThrowsError(try fixture.children.releaseReaped(process: process, generation: 4, epoch: reaped.epoch))
        XCTAssertTrue(reaped.outputDrained)
        XCTAssertFalse(reaped.descendantsVerified)
    }

    @MainActor
    func testBoundPortIsUsedForGatedLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try fixture.children.freezeBoundPort(4100)
        let process = try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                 mode: .candidate, generation: 7)
        XCTAssertEqual(process.environment?["HARNESS_PORT"], "4100")
        XCTAssertEqual(process.arguments, ["embedded-update", "standby"])
        _ = try await fixture.children.terminateAndReap(process: process, generation: 7,
                                                      epoch: try XCTUnwrap(fixture.server.endpoint).epoch)
    }

    @MainActor
    func testDescendantHeldOutputRetainsUncertainReapUntilActualEOF() async throws {
        let fixture = try Fixture(holdsOutput: true)
        defer { fixture.dispose() }
        var events: [BackendUpdateChildren.Exit] = []
        fixture.children.onExit = { events.append($0) }
        let process = try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                 mode: .initialPrevious, generation: 11)
        let descriptors = try retainedDescriptors(home: fixture.home)
        XCTAssertEqual(descriptors.count, 6)
        _ = try fixture.children.participant(process: process, generation: 11)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("descendant-ready").path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("descendant-ready").path))
        let epoch = try XCTUnwrap(fixture.server.endpoint).epoch
        do {
            _ = try await fixture.children.terminateAndReap(process: process, generation: 11, epoch: epoch,
                                                          timeout: .milliseconds(100))
            XCTFail("descendant-held output accepted as drained")
        } catch { XCTAssertEqual(error as? BackendUpdateChildren.Failure, .cleanupUncertain) }
        XCTAssertFalse(process.isRunning)
        fixture.server.retire(process, generation: 11)
        XCTAssertThrowsError(try fixture.children.releaseReaped(process: process, generation: 11, epoch: epoch))
        XCTAssertEqual(try retainedDescriptors(home: fixture.home), descriptors)
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].process === process)
        XCTAssertTrue(fixture.children.pending.contains { $0.process === process && $0.generation == 11 })
        let reaped = try await fixture.children.terminateAndReap(process: process, generation: 11, epoch: epoch)
        XCTAssertTrue(reaped.outputDrained)
        XCTAssertEqual(events.count, 1)
        XCTAssertFalse(fixture.children.pending.contains { $0.process === process })
    }

    @MainActor
    func testServerRegistrationRemainsUntilOwnerRetiresReapedChild() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let process = try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                 mode: .initialPrevious, generation: 12)
        let epoch = try XCTUnwrap(fixture.server.endpoint).epoch
        _ = try await fixture.children.terminateAndReap(process: process, generation: 12, epoch: epoch)
        let replacement = Process()
        replacement.executableURL = URL(fileURLWithPath: "/bin/sleep")
        replacement.arguments = ["30"]
        try replacement.run()
        defer {
            if replacement.isRunning { replacement.terminate() }
            replacement.waitUntilExit()
        }
        XCTAssertThrowsError(try fixture.server.register(replacement, generation: 13, role: .previous))
        fixture.server.retire(process, generation: 12)
        XCTAssertNoThrow(try fixture.server.register(replacement, generation: 13, role: .previous))
        fixture.server.retire(replacement, generation: 13)
    }

    private func retainedDescriptors(home: URL) throws -> Set<Int32> {
        let canonicalHome = try XCTUnwrap(realpath(home.path, nil))
        defer { free(canonicalHome) }
        let prefix = String(cString: canonicalHome)
        let descriptors = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap(Int32.init)
        return Set(descriptors.filter { descriptor in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &path) == 0 else { return false }
            let namedPath = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return namedPath == prefix || namedPath.hasPrefix(prefix + "/")
        })
    }

    @MainActor
    func testOwnedDescriptorsCloseOnceAcrossDescriptorReuse() throws {
        let original = open("/dev/null", O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(original, 0)
        var owned: BackendUpdateChildren.OwnedDescriptors? = BackendUpdateChildren.OwnedDescriptors([original])
        owned?.close()
        XCTAssertEqual(fcntl(original, F_GETFD), -1)
        let replacement = open("/dev/null", O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(replacement, 0)
        defer { Darwin.close(replacement) }
        XCTAssertEqual(replacement, original)
        owned?.close()
        owned = nil
        XCTAssertNotEqual(fcntl(replacement, F_GETFD), -1)
    }

    @MainActor
    func testInvalidNativeLaunchRollsBackDescriptorsWithoutClosingSentinels() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let sentinel = open("/dev/null", O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sentinel, 0)
        defer { Darwin.close(sentinel) }
        let before = try retainedDescriptors(home: fixture.home)
        try Data([0, 1, 2, 3, 4, 5]).write(to: fixture.installation.executable)
        XCTAssertEqual(chmod(fixture.installation.executable.path, 0o700), 0)
        XCTAssertThrowsError(try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                        mode: .initialPrevious, generation: 20))
        XCTAssertEqual(try retainedDescriptors(home: fixture.home), before)
        XCTAssertNotEqual(fcntl(sentinel, F_GETFD), -1)
        XCTAssertTrue(fixture.children.pending.isEmpty)
    }

    @MainActor
    func testReleaseReapedClosesOnlyExactRetiredChildDescriptorsAndPreservesGeneration() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let before = try retainedDescriptors(home: fixture.home)
        let process = try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                 mode: .initialPrevious, generation: 21)
        let owned = try retainedDescriptors(home: fixture.home).subtracting(before)
        XCTAssertEqual(owned.count, 6)
        let epoch = try XCTUnwrap(fixture.server.endpoint).epoch
        _ = try fixture.children.participant(process: process, generation: 21)
        XCTAssertThrowsError(try fixture.children.releaseReaped(process: process, generation: 21, epoch: epoch))
        XCTAssertThrowsError(try fixture.children.releaseReaped(process: Process(), generation: 21, epoch: epoch))
        XCTAssertThrowsError(try fixture.children.releaseReaped(process: process, generation: 22, epoch: epoch))
        XCTAssertThrowsError(try fixture.children.releaseReaped(process: process, generation: 21, epoch: "stale"))
        let reaped = try await fixture.children.terminateAndReap(process: process, generation: 21, epoch: epoch)
        XCTAssertTrue(reaped.processGroupGone)
        XCTAssertThrowsError(try fixture.children.releaseReaped(process: process, generation: 21, epoch: epoch))
        fixture.server.retire(process, generation: 21)
        try fixture.children.releaseReaped(process: process, generation: 21, epoch: epoch)
        XCTAssertEqual(try retainedDescriptors(home: fixture.home), before)
        for descriptor in owned { XCTAssertEqual(fcntl(descriptor, F_GETFD), -1) }
        let sentinel = open("/dev/null", O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sentinel, 0)
        defer { Darwin.close(sentinel) }
        XCTAssertThrowsError(try fixture.children.releaseReaped(process: process, generation: 21, epoch: epoch))
        XCTAssertNotEqual(fcntl(sentinel, F_GETFD), -1)
        XCTAssertThrowsError(try fixture.children.launch(installation: fixture.installation, release: fixture.release,
                                                        mode: .initialPrevious, generation: 21))
    }

}
