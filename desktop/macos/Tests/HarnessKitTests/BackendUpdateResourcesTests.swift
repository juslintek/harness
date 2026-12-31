import Darwin
import Foundation
import XCTest
@testable import HarnessKit

final class BackendUpdateResourcesTests: XCTestCase {
    private typealias Retained = BackendRetainedInstallation

    private final class Fixture {
        let home: URL
        let owner: Retained.Guard

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            owner = try Retained.Guard.acquire(home: home)
            try FileManager.default.createDirectory(at: home.appendingPathComponent("bin"), withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        func install(_ reference: String, fullMetadata: Bool = true) throws -> URL {
            let directory = home.appendingPathComponent("bin/" + reference)
            for path in ["", "bin", "ui", "adapters/.bin", "adapters/vendor"] {
                try FileManager.default.createDirectory(at: directory.appendingPathComponent(path), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            for path in ["bin/harness", "bin/harness-hook", "bin/harness-mcp-stdio", "adapters/vendor/acp"] {
                try Data(("executable " + reference + path).utf8).write(to: directory.appendingPathComponent(path))
                XCTAssertEqual(chmod(directory.appendingPathComponent(path).path, 0o700), 0)
            }
            try Data("<html>installed</html>".utf8).write(to: directory.appendingPathComponent("ui/index.html"))
            XCTAssertEqual(chmod(directory.appendingPathComponent("ui/index.html").path, 0o600), 0)
            for name in ["claude-agent-acp", "codex-acp"] {
                try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("adapters/.bin/" + name).path,
                                                           withDestinationPath: "../vendor/acp")
            }
            let capabilities = fullMetadata ? ",\"embeddedSelfupdate\":1,\"updateRequestsABI\":1" : ""
            let metadata = "{\"backend\":\"zig\",\"version\":\"\(reference)\",\"commit\":\"\(String(repeating: "a", count: 40))\",\"freshLinuxRuns\":true,\"controlProtocol\":1\(capabilities)}"
            try Data(metadata.utf8).write(to: directory.appendingPathComponent("version.json"))
            XCTAssertEqual(chmod(directory.appendingPathComponent("version.json").path, 0o600), 0)
            return directory
        }

        func point(_ reference: String) throws {
            try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent("bin/current").path,
                                                       withDestinationPath: reference + "/bin/harness")
        }

        func pin(_ reference: String) throws -> Retained.Pin { try Retained.pin(reference: reference, guard: owner) }
        deinit { try? FileManager.default.removeItem(at: home) }
    }

    func testPinUsesActualRetainedMetadataAndDoesNotRequireCurrent() throws {
        let fixture = try Fixture()
        let installed = try fixture.install("candidate")
        let pin = try fixture.pin("candidate")
        XCTAssertEqual(pin.installation.directory.path, installed.path)
        XCTAssertEqual(pin.release.version, "candidate")
        XCTAssertEqual(pin.release.commit, String(repeating: "a", count: 40))
        XCTAssertEqual(pin.release.directoryId.inode, String(pin.installation.directoryIdentity.inode))
        try pin.assertUnchanged()
        XCTAssertThrowsError(try Retained.current(previous: pin))
    }

    func testMissingIncompleteUnsafeAndLegacyResourcesAreRefused() throws {
        for path in ["bin/harness-hook", "ui/index.html", "adapters/vendor/acp", "version.json"] {
            let fixture = try Fixture()
            let directory = try fixture.install("candidate")
            try FileManager.default.removeItem(at: directory.appendingPathComponent(path))
            XCTAssertThrowsError(try fixture.pin("candidate"), path)
        }
        let fixture = try Fixture()
        _ = try fixture.install("legacy", fullMetadata: false)
        XCTAssertThrowsError(try fixture.pin("legacy"))
        for reference in ["current", "..", "../candidate", "/candidate", ""] {
            XCTAssertThrowsError(try fixture.pin(reference))
        }
    }

    func testAdditionalBinaryUnsafeAdapterMetadataAndPermissionsAreRefused() throws {
        for variant in ["binary", "adapter", "metadata", "root", "writable", "hardlink"] {
            let fixture = try Fixture()
            let directory = try fixture.install("candidate")
            switch variant {
            case "binary": try Data("extra".utf8).write(to: directory.appendingPathComponent("bin/extra"))
            case "adapter":
                let adapter = directory.appendingPathComponent("adapters/.bin/codex-acp")
                try FileManager.default.removeItem(at: adapter)
                try FileManager.default.createSymbolicLink(atPath: adapter.path, withDestinationPath: "../../../outside")
            case "metadata":
                let receipt = directory.appendingPathComponent("version.json")
                let original = try String(contentsOf: receipt, encoding: .utf8)
                try Data(original.replacingOccurrences(of: "\"controlProtocol\":1", with: "\"controlProtocol\":1.0").utf8).write(to: receipt)
            case "root": XCTAssertEqual(chmod(directory.path, 0o755), 0)
            case "writable": XCTAssertEqual(chmod(directory.appendingPathComponent("ui/index.html").path, 0o666), 0)
            default:
                XCTAssertEqual(link(directory.appendingPathComponent("bin/harness").path,
                                    fixture.home.appendingPathComponent("linked").path), 0)
            }
            XCTAssertThrowsError(try fixture.pin("candidate"), variant)
        }
    }

    func testPinnedBytesModesLinksExtraEntriesAndDirectoryReplacementAreDetected() throws {
        for mutation in ["bytes", "mode", "link", "extra", "directory", "metadata", "bin", "guard"] {
            let fixture = try Fixture()
            let directory = try fixture.install("candidate")
            let pin = try fixture.pin("candidate")
            switch mutation {
            case "bytes": try Data("changed".utf8).write(to: directory.appendingPathComponent("bin/harness"))
            case "mode": XCTAssertEqual(chmod(directory.appendingPathComponent("bin/harness").path, 0o755), 0)
            case "link":
                let path = directory.appendingPathComponent("adapters/.bin/codex-acp")
                try FileManager.default.removeItem(at: path)
                try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: "../vendor/acp")
            case "extra": try Data().write(to: directory.appendingPathComponent("extra"))
            case "directory":
                try FileManager.default.moveItem(at: directory, to: fixture.home.appendingPathComponent("moved"))
                _ = try fixture.install("candidate")
            case "metadata": try Data("{}".utf8).write(to: directory.appendingPathComponent("version.json"))
            case "bin": XCTAssertEqual(chmod(fixture.home.appendingPathComponent("bin").path, 0o777), 0)
            default: try fixture.owner.release()
            }
            XCTAssertThrowsError(try pin.assertUnchanged(), mutation)
        }
    }

    func testCurrentPublishesOnlyValidatedSameHomePinAndRequiresExactPointer() throws {
        let fixture = try Fixture()
        _ = try fixture.install("previous")
        _ = try fixture.install("candidate")
        try fixture.point("previous")
        let previous = try fixture.pin("previous")
        let candidate = try fixture.pin("candidate")
        let current = try Retained.current(previous: previous)
        try current.requireCurrent(previous)
        try current.publish(candidate)
        try current.requireCurrent(candidate)
        XCTAssertThrowsError(try current.requireCurrent(previous))
        XCTAssertThrowsError(try current.publish(previous))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appendingPathComponent("bin/current").path),
                       "candidate/bin/harness")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.home.appendingPathComponent("bin").path).sorted(),
                       ["candidate", "current", "previous"])
    }

    func testForeignHomeAndReplacementCurrentArePreserved() throws {
        let fixture = try Fixture()
        let foreign = try Fixture()
        _ = try fixture.install("previous")
        _ = try foreign.install("candidate")
        try fixture.point("previous")
        let previous = try fixture.pin("previous")
        let current = try Retained.current(previous: previous)
        XCTAssertThrowsError(try current.publish(foreign.pin("candidate")))
        let pointer = fixture.home.appendingPathComponent("bin/current")
        try FileManager.default.moveItem(at: pointer, to: fixture.home.appendingPathComponent("old-current"))
        try fixture.point("previous")
        XCTAssertThrowsError(try current.requireCurrent(previous))
        XCTAssertThrowsError(try current.publish(previous))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: pointer.path), "previous/bin/harness")
    }

    func testCandidateMutationBlocksPublicationWithoutChangingCurrent() throws {
        let fixture = try Fixture()
        _ = try fixture.install("previous")
        let directory = try fixture.install("candidate")
        try fixture.point("previous")
        let previous = try fixture.pin("previous")
        let candidate = try fixture.pin("candidate")
        let current = try Retained.current(previous: previous)
        try Data("changed".utf8).write(to: directory.appendingPathComponent("ui/index.html"))
        XCTAssertThrowsError(try current.publish(candidate))
        try current.requireCurrent(previous)
    }
}
