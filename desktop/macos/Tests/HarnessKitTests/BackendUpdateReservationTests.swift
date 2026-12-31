import Darwin
import Foundation
import XCTest
@testable import HarnessKit

@MainActor
final class BackendUpdateReservationTests: XCTestCase {
    private let epoch = String(repeating: "a", count: 32)

    private func profile() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-reservation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private func plan(owner: BackendRetainedInstallation.Guard, snapshot: BackendUpdateWire.FsID, port: UInt16 = 4100) -> BackendUpdateWire.Plan {
        let pin = BackendUpdateWire.Pin(id: "update", repo: "/repo", branch: "main", commitSha: String(repeating: "b", count: 40),
                                        createdBy: "admin", createdAt: 100, decidedBy: "reviewer", decidedAt: 200,
                                        flaggedPathsJson: "[ \"é\" ]")
        let previous = BackendUpdateWire.Release(ref: "old", version: "0.1.0", commit: String(repeating: "c", count: 40),
                                                 directoryId: .init(device: "1", inode: "2"))
        let candidate = BackendUpdateWire.Release(ref: "new", version: "0.1.0", commit: pin.commitSha,
                                                  directoryId: .init(device: "1", inode: "3"))
        return .init(pin: pin, previous: previous, candidate: candidate,
                     homeId: .init(device: String(owner.homeIdentity.device), inode: String(owner.homeIdentity.inode)),
                     instanceId: "0190a0b0-0000-7000-8000-000000000000", port: port,
                     snapshotDirectoryId: snapshot, updateRequestsABI: 1)
    }

    private func create(_ owner: BackendRetainedInstallation.Guard) throws -> BackendUpdateReservation {
        try BackendUpdateReservation.create(epoch: epoch, owner: owner) { self.plan(owner: owner, snapshot: $0) }
    }

    private func receipt(_ reservation: BackendUpdateReservation, home: URL) -> URL {
        home.appendingPathComponent(".embedded-update/\(reservation.transaction)/receipt.json")
    }

    private func fields(_ reservation: BackendUpdateReservation, home: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipt(reservation, home: home))) as? [String: Any])
    }

    func testDurableReservationFreezesActualSnapshotDirectoryAndExactPlan() throws {
        let home = try profile()
        let owner = try BackendRetainedInstallation.Guard.acquire(home: home)
        defer { try? owner.release() }
        let reservation = try create(owner)
        XCTAssertEqual(reservation.transaction.count, 32)
        let stored = try fields(reservation, home: home)
        XCTAssertEqual(stored["phase"] as? String, "reserved")
        XCTAssertEqual(stored["epoch"] as? String, epoch)
        XCTAssertEqual(stored["transaction"] as? String, reservation.transaction)
        let frozen = try XCTUnwrap(stored["plan"] as? [String: Any])
        let pin = try XCTUnwrap(frozen["pin"] as? [String: Any])
        XCTAssertEqual(Data(try XCTUnwrap(pin["flaggedPathsJson"] as? String).utf8), Data(reservation.plan.pin.flaggedPathsJson.utf8))
        var attributes = stat()
        XCTAssertEqual(lstat(receipt(reservation, home: home).deletingLastPathComponent().path, &attributes), 0)
        XCTAssertEqual(reservation.plan.snapshotDirectoryId.inode, String(attributes.st_ino))
        XCTAssertEqual(lstat(receipt(reservation, home: home).path, &attributes), 0)
        XCTAssertEqual(attributes.st_mode & 0o7777, 0o600)
        XCTAssertThrowsError(try BackendUpdateColdStart.requireClear(home: home))
    }

    func testCommitTimestampIsFrozenAndActivationCannotBeReversed() throws {
        let home = try profile()
        let owner = try BackendRetainedInstallation.Guard.acquire(home: home)
        defer { try? owner.release() }
        let reservation = try create(owner)
        XCTAssertThrowsError(try reservation.markActivationPossible())
        XCTAssertEqual(reservation.phase, .reserved)
        XCTAssertThrowsError(try reservation.acceptCommit(swappingAt: 0))
        XCTAssertEqual(reservation.phase, .reserved)
        try reservation.acceptCommit(swappingAt: 300)
        XCTAssertEqual(reservation.swappingAt, 300)
        XCTAssertEqual(try fields(reservation, home: home)["phase"] as? String, "commitAccepted")
        XCTAssertThrowsError(try reservation.acceptCommit(swappingAt: 301))
        XCTAssertEqual(reservation.swappingAt, 300)
        try reservation.markActivationPossible()
        XCTAssertEqual(reservation.phase, .activationPossible)
        XCTAssertEqual(try fields(reservation, home: home)["phase"] as? String, "activationPossible")
        XCTAssertThrowsError(try reservation.markActivationPossible())
        XCTAssertThrowsError(try reservation.acceptCommit(swappingAt: 301))
        XCTAssertEqual(reservation.swappingAt, 300)
    }

    func testActivationIntentPrecedesEveryPersistenceAttemptAndPreservesReplacement() throws {
        let home = try profile()
        let owner = try BackendRetainedInstallation.Guard.acquire(home: home)
        defer { try? owner.release() }
        let reservation = try create(owner)
        try reservation.acceptCommit(swappingAt: 300)
        let path = receipt(reservation, home: home)
        let moved = path.appendingPathExtension("retained")
        try FileManager.default.moveItem(at: path, to: moved)
        let replacement = Data("unrelated replacement".utf8)
        try replacement.write(to: path)
        XCTAssertThrowsError(try reservation.markActivationPossible())
        XCTAssertEqual(reservation.phase, .activationPossible)
        XCTAssertEqual(reservation.swappingAt, 300)
        XCTAssertEqual(try Data(contentsOf: path), replacement)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(contentsOf: moved)) as? [String: Any])?["phase"] as? String, "commitAccepted")
        XCTAssertThrowsError(try BackendUpdateColdStart.requireClear(home: home))
    }

    func testUnknownCommitPersistenceOutcomeCannotReturnToPrecommit() throws {
        let home = try profile()
        let owner = try BackendRetainedInstallation.Guard.acquire(home: home)
        defer { try? owner.release() }
        let reservation = try create(owner)
        try FileManager.default.removeItem(at: receipt(reservation, home: home))
        XCTAssertThrowsError(try reservation.acceptCommit(swappingAt: 300))
        XCTAssertEqual(reservation.phase, .commitAccepted)
        XCTAssertEqual(reservation.swappingAt, 300)
        XCTAssertThrowsError(try reservation.acceptCommit(swappingAt: 301))
        XCTAssertThrowsError(try BackendUpdateColdStart.requireClear(home: home))
    }

    func testReleasedGuardCannotPublishActivationAndStillRetainsPossibleState() throws {
        let home = try profile()
        let owner = try BackendRetainedInstallation.Guard.acquire(home: home)
        let reservation = try create(owner)
        try reservation.acceptCommit(swappingAt: 300)
        try owner.release()
        XCTAssertThrowsError(try reservation.markActivationPossible())
        XCTAssertEqual(reservation.phase, .activationPossible)
        XCTAssertEqual(try fields(reservation, home: home)["phase"] as? String, "commitAccepted")
    }

    func testDisposalAndNewGuardNeverAdoptOrClearPersistedReservation() throws {
        let home = try profile()
        do {
            let owner = try BackendRetainedInstallation.Guard.acquire(home: home)
            _ = try create(owner)
            try owner.release()
        }
        let replacementOwner = try BackendRetainedInstallation.Guard.acquire(home: home)
        defer { try? replacementOwner.release() }
        XCTAssertThrowsError(try create(replacementOwner))
        XCTAssertThrowsError(try BackendUpdateColdStart.requireClear(home: home))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".embedded-update").path).count, 1)
    }

    func testInvalidPlanCannotProducePreparedReceiptAndFailedStageStillBlocksColdStart() throws {
        let home = try profile()
        let owner = try BackendRetainedInstallation.Guard.acquire(home: home)
        defer { try? owner.release() }
        XCTAssertThrowsError(try BackendUpdateReservation.create(epoch: epoch, owner: owner) {
            self.plan(owner: owner, snapshot: $0, port: 0)
        })
        XCTAssertThrowsError(try BackendUpdateColdStart.requireClear(home: home))
        let transactions = try FileManager.default.contentsOfDirectory(at: home.appendingPathComponent(".embedded-update"), includingPropertiesForKeys: nil)
        XCTAssertEqual(transactions.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactions[0].appendingPathComponent("receipt.json").path))
    }

    func testSharedGuardExcludesConcurrentBootstrapOrReservation() throws {
        let home = try profile()
        let owner = try BackendRetainedInstallation.Guard.acquire(home: home)
        defer { try? owner.release() }
        XCTAssertThrowsError(try BackendRetainedInstallation.Guard.acquire(home: home))
        let reservation = try create(owner)
        try reservation.acceptCommit(swappingAt: 300)
        XCTAssertThrowsError(try BackendRetainedInstallation.Guard.acquire(home: home))
        try owner.assertHeld()
    }
}
