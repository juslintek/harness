import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import HarnessKit

final class BackendRetainedInstallationTests: XCTestCase {
    private typealias Retained = BackendRetainedInstallation

    private final class Fixture {
        let root: URL
        let resources: URL
        let home: URL
        let reference = "native-v1"
        let bytes: Data
        let metadata: Retained.Metadata

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            resources = root.appendingPathComponent("Resources")
            home = root.appendingPathComponent("home")
            bytes = Data("{\"backend\":\"zig\",\"version\":\"test-v1\",\"commit\":\"\(String(repeating: "a", count: 40))\",\"freshLinuxRuns\":true,\"controlProtocol\":1}".utf8)
            metadata = try Retained.Metadata(captured: bytes)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for path in ["ui/assets", "adapters/.bin", "adapters/claude/bin", "adapters/codex/bin"] {
                try FileManager.default.createDirectory(at: resources.appendingPathComponent(path), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o755])
            }
            for (name, mode) in [("harness", 0o751), ("harness-hook", 0o711), ("harness-mcp-stdio", 0o755),
                                 ("adapters/claude/bin/acp", 0o755), ("adapters/codex/bin/acp", 0o751)] {
                try write(name, Data([0xcf, 0xfa, 0xed, 0xfe, 0, 1, 0, 0xff] + Array(name.utf8)), mode: mode)
            }
            try write("ui/index.html", Data("<html>retained</html>".utf8), mode: 0o644)
            try write("ui/assets/app.js", Data("retained()".utf8), mode: 0o640)
            try link("../claude/bin/acp", "adapters/.bin/claude-agent-acp")
            try link("../codex/bin/acp", "adapters/.bin/codex-acp")
        }

        func write(_ name: String, _ bytes: Data, mode: Int = 0o600) throws {
            let url = resources.appendingPathComponent(name)
            try bytes.write(to: url)
            XCTAssertEqual(chmod(url.path, mode_t(mode)), 0)
        }

        func link(_ target: String, _ name: String) throws {
            try FileManager.default.createSymbolicLink(atPath: resources.appendingPathComponent(name).path,
                                                       withDestinationPath: target)
        }

        func bootstrap() throws -> Retained.Installation {
            try Retained.bootstrap(resources: resources, home: home, reference: reference,
                                   capturedMetadata: bytes, expectedMetadata: metadata)
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    func testGuardScopedCurrentSelectionRejectsUnsafeTargetsAndUsesExactExistingPin() throws {
        let fixture = try Fixture()
        let full = String(decoding: fixture.bytes, as: UTF8.self)
            .replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":1,\"embeddedSelfupdate\":1,\"updateRequestsABI\":1")
        let bytes = Data(full.utf8)
        let owner = try Retained.Guard.acquire(home: fixture.home)
        XCTAssertNil(try Retained.selected(guard: owner))
        _ = try Retained.bootstrap(resources: fixture.resources, reference: fixture.reference, capturedMetadata: bytes,
                                   expectedMetadata: Retained.Metadata(captured: bytes), guard: owner)
        let selected = try XCTUnwrap(Retained.selected(guard: owner))
        XCTAssertEqual(selected.release.ref, fixture.reference)
        try selected.assertUnchanged()
        let current = fixture.home.appendingPathComponent("bin/current")
        for destination in ["../native-v1/bin/harness", "/native-v1/bin/harness", "native-v1//bin/harness",
                            "native-v1/bin/../bin/harness", "native-v1/bin/harness/", "native-v1/bin/harness-hook", "missing/bin/harness"] {
            try FileManager.default.removeItem(at: current)
            try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: destination)
            XCTAssertThrowsError(try Retained.selected(guard: owner), destination)
        }
        try FileManager.default.removeItem(at: current)
        try Data().write(to: current)
        XCTAssertThrowsError(try Retained.selected(guard: owner))
        try owner.release()
    }

    func testCompleteInstallationPreservesBytesModesAndSurvivesSourceRemoval() throws {
        let fixture = try Fixture()
        let installed = try fixture.bootstrap()
        XCTAssertFalse(installed.reused)
        XCTAssertEqual(installed.metadata, fixture.metadata)
        for name in ["harness", "harness-hook", "harness-mcp-stdio", "ui/index.html", "ui/assets/app.js",
                     "adapters/claude/bin/acp", "adapters/codex/bin/acp"] {
            let source = fixture.resources.appendingPathComponent(name)
            let target = installed.directory.appendingPathComponent(name.hasPrefix("harness") ? "bin/" + name : name)
            XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: target))
            XCTAssertEqual(try mode(source), try mode(target))
        }
        XCTAssertEqual(try Data(contentsOf: installed.directory.appendingPathComponent("version.json")), fixture.bytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appendingPathComponent("bin/current").path),
                       "native-v1/bin/harness")
        let adapter = installed.directory.appendingPathComponent("adapters/.bin/codex-acp")
        XCTAssertEqual(try Data(contentsOf: adapter), try Data(contentsOf: fixture.resources.appendingPathComponent("adapters/codex/bin/acp")))
        try FileManager.default.removeItem(at: fixture.resources)
        XCTAssertFalse(try Data(contentsOf: installed.executable).isEmpty)
        XCTAssertFalse(try Data(contentsOf: adapter).isEmpty)
        XCTAssertEqual(try mode(installed.directory.appendingPathComponent("version.json")), 0o600)
    }

    func testMatchingCurrentReusesExactCompleteResourcesWithoutWrites() throws {
        let fixture = try Fixture()
        let first = try fixture.bootstrap()
        let guardPath = fixture.home.appendingPathComponent(".embedded-bootstrap.lock")
        let guardIdentity = try identity(guardPath)
        let second = try fixture.bootstrap()
        XCTAssertTrue(second.reused)
        XCTAssertEqual(first.directoryIdentity, second.directoryIdentity)
        XCTAssertEqual(guardIdentity, try identity(guardPath))
        try fixture.write("ui/assets/app.js", Data("changed()".utf8), mode: 0o640)
        XCTAssertThrowsError(try fixture.bootstrap())
        XCTAssertEqual(try Data(contentsOf: first.directory.appendingPathComponent("ui/assets/app.js")), Data("retained()".utf8))
    }

    func testMetadataRejectsMalformedUnknownDuplicateAndNoncanonicalValues() throws {
        let fixture = try Fixture()
        let original = String(decoding: fixture.bytes, as: UTF8.self)
        let invalid = [
            original.replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":1.0"),
            original.replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":1e0"),
            original.replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":true"),
            original.replacingOccurrences(of: "\"freshLinuxRuns\":true", with: "\"freshLinuxRuns\":1"),
            original.replacingOccurrences(of: "\"backend\":\"zig\"", with: "\"backend\":\"bun\""),
            original.replacingOccurrences(of: "\"version\":\"test-v1\"", with: "\"version\":\"\""),
            original.replacingOccurrences(of: "\"version\":\"test-v1\"", with: "\"version\":\"test\\u0000v1\""),
            original.replacingOccurrences(of: String(repeating: "a", count: 40), with: "abc123"),
            original.replacingOccurrences(of: String(repeating: "a", count: 40), with: String(repeating: "A", count: 40)),
            original.replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":1,\"backend\":\"zig\""),
            original.replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":1,\"embeddedSelfupdate\":1"),
            "\u{feff}" + original
        ]
        for text in invalid {
            XCTAssertThrowsError(try Retained.bootstrap(resources: fixture.resources, home: fixture.home,
                                                      reference: fixture.reference, capturedMetadata: Data(text.utf8),
                                                      expectedMetadata: fixture.metadata), text)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("bin").path))
        let full64 = original.replacingOccurrences(of: String(repeating: "a", count: 40), with: String(repeating: "b", count: 64))
        XCTAssertEqual(try Retained.Metadata(captured: Data(full64.utf8)).commit.count, 64)
    }

    func testCapturedAndPackagedMetadataMustMatchExactly() throws {
        let fixture = try Fixture()
        try fixture.write("version.json", fixture.bytes)
        _ = try fixture.bootstrap()
        try fixture.write("version.json", Data((String(decoding: fixture.bytes, as: UTF8.self) + "\n").utf8))
        XCTAssertThrowsError(try fixture.bootstrap())
        XCTAssertThrowsError(try Retained.bootstrap(resources: fixture.resources, home: fixture.home, reference: fixture.reference,
                                                  capturedMetadata: fixture.bytes,
                                                  expectedMetadata: .init(version: "another", commit: fixture.metadata.commit, freshLinuxRuns: true)))
    }

    func testCompleteCapabilityMetadataIsPreservedAndPartialOrMalformedPairsRefused() throws {
        let fixture = try Fixture()
        let original = String(decoding: fixture.bytes, as: UTF8.self)
        let full = original.replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":1,\"embeddedSelfupdate\":1,\"updateRequestsABI\":1")
        let encoded = Data(full.utf8)
        let metadata = try Retained.Metadata(captured: encoded)
        XCTAssertTrue(metadata.supportsEmbeddedSelfupdate)
        XCTAssertFalse(fixture.metadata.supportsEmbeddedSelfupdate)
        XCTAssertNotEqual(metadata, fixture.metadata)
        let installed = try Retained.bootstrap(resources: fixture.resources, home: fixture.home, reference: fixture.reference,
                                              capturedMetadata: encoded, expectedMetadata: metadata)
        XCTAssertEqual(try Data(contentsOf: installed.directory.appendingPathComponent("version.json")), encoded)
        for addition in ["\"embeddedSelfupdate\":1", "\"updateRequestsABI\":1", "\"embeddedSelfupdate\":true,\"updateRequestsABI\":1",
                         "\"embeddedSelfupdate\":1,\"updateRequestsABI\":1.0", "\"embeddedSelfupdate\":1,\"updateRequestsABI\":2"] {
            let invalid = original.replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":1," + addition)
            XCTAssertThrowsError(try Retained.Metadata(captured: Data(invalid.utf8)), invalid)
        }
    }

    func testGuardExcludesIndependentProcessUntilRelease() throws {
        let fixture = try Fixture()
        let held = try Retained.Guard.acquire(home: fixture.home)
        func probe() throws -> Int32 {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.arguments = ["-c", "import fcntl, os, sys\nfd=os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)\ntry: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\nexcept BlockingIOError: sys.exit(14)\nos.close(fd)", fixture.home.appendingPathComponent(".embedded-bootstrap.lock").path]
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus
        }
        XCTAssertEqual(try probe(), 14)
        try held.release()
        XCTAssertEqual(try probe(), 0)
    }

    func testMissingAndNonexecutableResourcesRefuseBeforePublishing() throws {
        for name in ["harness", "harness-hook", "harness-mcp-stdio", "ui/index.html", "adapters/.bin/codex-acp"] {
            let fixture = try Fixture()
            try FileManager.default.removeItem(at: fixture.resources.appendingPathComponent(name))
            XCTAssertThrowsError(try fixture.bootstrap(), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("bin/current").path))
        }
        for name in ["harness", "adapters/codex/bin/acp"] {
            let fixture = try Fixture()
            XCTAssertEqual(chmod(fixture.resources.appendingPathComponent(name).path, 0o644), 0)
            XCTAssertThrowsError(try fixture.bootstrap())
        }
        let empty = try Fixture()
        try empty.write("harness", Data(), mode: 0o755)
        XCTAssertThrowsError(try empty.bootstrap())
    }

    func testEveryExecutableRequiresOwnerExecuteWithoutChangingSourcePermissions() throws {
        let executables = ["harness", "harness-hook", "harness-mcp-stdio", "adapters/claude/bin/acp", "adapters/codex/bin/acp"]
        for name in executables {
            for permissions: mode_t in [0o641, 0o654] {
                let fixture = try Fixture()
                let source = fixture.resources.appendingPathComponent(name)
                let originalBytes = try Data(contentsOf: source)
                XCTAssertEqual(chmod(source.path, permissions), 0)
                XCTAssertThrowsError(try fixture.bootstrap(), "\(name) mode \(String(permissions, radix: 8))")
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("bin/current").path), name)
                XCTAssertEqual(try mode(source), permissions)
                XCTAssertEqual(try Data(contentsOf: source), originalBytes)
            }
        }
    }

    func testSymlinkEscapeAbsoluteDanglingLoopAndRelocatedTargetAreRefused() throws {
        for target in ["/bin/sh", "../../../outside", "../codex/bin/missing", "codex-acp", "../../harness"] {
            let fixture = try Fixture()
            let path = "adapters/.bin/codex-acp"
            try FileManager.default.removeItem(at: fixture.resources.appendingPathComponent(path))
            try fixture.link(target, path)
            XCTAssertThrowsError(try fixture.bootstrap(), target)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("bin/current").path))
        }
        let fixture = try Fixture()
        try fixture.link("../harness", "ui/backend")
        XCTAssertThrowsError(try fixture.bootstrap())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("bin/current").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.home.appendingPathComponent("bin").path), [])
    }

    func testExistingWrongCurrentAndOrphanedVersionNeverRepaired() throws {
        for current in ["other/bin/harness", "/tmp/untrusted", "native-v1", "native-v1/bin/missing"] {
            let fixture = try Fixture()
            let bin = fixture.home.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent("current").path, withDestinationPath: current)
            XCTAssertThrowsError(try fixture.bootstrap())
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: bin.appendingPathComponent("current").path), current)
        }
        let fixture = try Fixture()
        let version = fixture.home.appendingPathComponent("bin/native-v1")
        try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("preserved".utf8).write(to: version.appendingPathComponent("unrelated"))
        XCTAssertThrowsError(try fixture.bootstrap())
        XCTAssertEqual(try Data(contentsOf: version.appendingPathComponent("unrelated")), Data("preserved".utf8))
    }

    func testIncompleteOrModifiedRetainedInstallationNeverRepaired() throws {
        for name in ["bin/harness", "ui/index.html", "adapters/codex/bin/acp", "version.json"] {
            let fixture = try Fixture()
            let installed = try fixture.bootstrap()
            let target = installed.directory.appendingPathComponent(name)
            try FileManager.default.removeItem(at: target)
            XCTAssertThrowsError(try fixture.bootstrap())
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
        let fixture = try Fixture()
        let installed = try fixture.bootstrap()
        XCTAssertEqual(chmod(installed.executable.path, 0o755), 0)
        XCTAssertThrowsError(try fixture.bootstrap())
        let changedDirectory = try Fixture()
        let retained = try changedDirectory.bootstrap()
        XCTAssertEqual(chmod(retained.directory.path, 0o755), 0)
        XCTAssertThrowsError(try changedDirectory.bootstrap())
        let hardlinked = try Fixture()
        let linked = try hardlinked.bootstrap()
        XCTAssertEqual(link(linked.executable.path, hardlinked.root.appendingPathComponent("outside-link").path), 0)
        XCTAssertThrowsError(try hardlinked.bootstrap())
    }

    func testSharedGuardExcludesConcurrentBootstrapAndSurvivesRelease() throws {
        let fixture = try Fixture()
        let guardPath = fixture.home.appendingPathComponent(".embedded-bootstrap.lock")
        let held = try Retained.Guard.acquire(home: fixture.home)
        let first = try identity(guardPath)
        XCTAssertThrowsError(try Retained.Guard.acquire(home: fixture.home)) { XCTAssertEqual($0 as? Retained.Failure, .busy) }
        XCTAssertThrowsError(try fixture.bootstrap()) { XCTAssertEqual($0 as? Retained.Failure, .busy) }
        try held.release()
        XCTAssertEqual(first, try identity(guardPath))
        XCTAssertThrowsError(try held.assertHeld())
        _ = try fixture.bootstrap()
        XCTAssertEqual(first, try identity(guardPath))
    }

    func testReplacedGuardAndHomeFailClosedPreservingReplacement() throws {
        let fixture = try Fixture()
        let held = try Retained.Guard.acquire(home: fixture.home)
        let lock = fixture.home.appendingPathComponent(".embedded-bootstrap.lock")
        try FileManager.default.moveItem(at: lock, to: fixture.home.appendingPathComponent("original-lock"))
        try Data("replacement".utf8).write(to: lock)
        XCTAssertThrowsError(try held.assertHeld())
        XCTAssertThrowsError(try held.release())
        XCTAssertEqual(try Data(contentsOf: lock), Data("replacement".utf8))
        try FileManager.default.moveItem(at: fixture.home, to: fixture.root.appendingPathComponent("original-home"))
        try FileManager.default.createDirectory(at: fixture.home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try held.assertHeld())
    }

    func testPendingReservationsAndUnsafePendingRootBlock() throws {
        for variant in ["nonempty", "file", "symlink", "mode"] {
            let fixture = try Fixture()
            let pending = fixture.home.appendingPathComponent(".embedded-update")
            if variant == "file" { try Data().write(to: pending) }
            else if variant == "symlink" {
                try FileManager.default.createSymbolicLink(atPath: pending.path, withDestinationPath: fixture.resources.path)
            } else {
                try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false, attributes: [.posixPermissions: variant == "mode" ? 0o755 : 0o700])
                if variant == "nonempty" { try Data().write(to: pending.appendingPathComponent("transaction")) }
            }
            XCTAssertThrowsError(try fixture.bootstrap(), variant)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("bin").path))
        }
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.home.appendingPathComponent(".embedded-update"), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        _ = try fixture.bootstrap()
    }

    func testOwnedCleanupPreservesReplacementDirectoriesFilesAndUnknownEntries() throws {
        let fixture = try Fixture()
        let held = try Retained.Guard.acquire(home: fixture.home)
        let directory = try Retained.OwnedDirectory(parent: held.directoryFD, name: "owned")
        let original = fixture.home.appendingPathComponent("owned")
        try Data("original".utf8).write(to: original.appendingPathComponent("file"))
        directory.files["file"] = try identity(original.appendingPathComponent("file"))
        try FileManager.default.moveItem(at: original.appendingPathComponent("file"), to: original.appendingPathComponent("moved"))
        try Data("replacement".utf8).write(to: original.appendingPathComponent("file"))
        directory.cleanup()
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("file")), Data("replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("moved")), Data("original".utf8))
        try FileManager.default.moveItem(at: original, to: fixture.home.appendingPathComponent("moved-directory"))
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        try Data("unrelated".utf8).write(to: original.appendingPathComponent("sentinel"))
        directory.cleanup()
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("sentinel")), Data("unrelated".utf8))
        try held.release()
    }

    private final class ResourceMutation: @unchecked Sendable {
        let lock = NSLock()
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        private var stopped = false

        func stop() {
            lock.lock()
            stopped = true
            lock.unlock()
        }

        func run(_ path: String, replacement: Bool) {
            let fd = open(path, O_WRONLY | O_CLOEXEC)
            guard fd >= 0 else { started.signal(); finished.signal(); return }
            defer { close(fd); finished.signal() }
            var value: UInt8 = 0
            started.signal()
            while true {
                lock.lock()
                let done = stopped
                lock.unlock()
                if done { return }
                value &+= 1
                if replacement {
                    let candidate = path + ".replacement"
                    let output = open(candidate, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
                    if output >= 0 {
                        _ = write(output, &value, 1)
                        close(output)
                        _ = rename(candidate, path)
                    }
                } else {
                    _ = pwrite(fd, &value, 1, 0)
                }
            }
        }
    }

    func testSourceMutationAndReplacementDuringInventoryAreRefused() throws {
        for replacement in [false, true] {
            let fixture = try Fixture()
            try fixture.write("ui/assets/large.bin", Data(repeating: 0x61, count: 32 * 1024 * 1024), mode: 0o644)
            let target = fixture.resources.appendingPathComponent("ui/assets/large.bin").path
            let mutation = ResourceMutation()
            DispatchQueue.global().async { mutation.run(target, replacement: replacement) }
            XCTAssertEqual(mutation.started.wait(timeout: .now() + 5), .success)
            defer {
                mutation.stop()
                XCTAssertEqual(mutation.finished.wait(timeout: .now() + 5), .success)
            }
            XCTAssertThrowsError(try fixture.bootstrap())
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("bin/current").path))
        }
    }

    private func mode(_ url: URL) throws -> mode_t {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { throw Retained.Failure.system("test stat", errno) }
        return status.st_mode & 0o7777
    }

    private func identity(_ url: URL) throws -> Retained.Identity {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { throw Retained.Failure.system("test stat", errno) }
        return Retained.Identity(status)
    }
}
