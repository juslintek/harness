import Darwin
import Foundation
import HarnessSQLite
import XCTest
@testable import HarnessKit

@MainActor
final class BackendUpdateColdStartTests: XCTestCase {
    private func profile() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-cold-start-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private func database(_ home: URL, sql: String, cleanWAL: Bool = false) throws -> OpaquePointer {
        var database: OpaquePointer?
        guard sqlite3_open_v2(home.appendingPathComponent("harness.db").path, &database,
                             SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let database else { throw NSError(domain: "cold-start.open", code: 1) }
        if cleanWAL {
            var persist: Int32 = 0
            guard sqlite3_file_control(database, "main", SQLITE_FCNTL_PERSIST_WAL, &persist) == SQLITE_OK else {
                sqlite3_close(database)
                throw NSError(domain: "cold-start.persist-wal", code: 1)
            }
        }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw NSError(domain: "cold-start.seed", code: 1)
        }
        return database
    }

    private func blocked(_ home: URL, _ failure: BackendUpdateColdStart.Failure) {
        XCTAssertThrowsError(try BackendUpdateColdStart.requireClear(home: home)) { error in
            XCTAssertEqual(error as? BackendUpdateColdStart.Failure, failure)
        }
    }

    func testMissingProfileAndDatabaseRemainAbsent() throws {
        let home = try profile()
        let missing = home.appendingPathComponent("missing")
        try BackendUpdateColdStart.requireClear(home: missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        try BackendUpdateColdStart.requireClear(home: home)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [])
    }

    func testAnyUnretiredReceiptOrPartialDirectoryBlocksWithoutInterpretation() throws {
        for content in [Data(), Data("bad json".utf8), Data("{\"phase\":\"done\"}".utf8)] {
            let home = try profile()
            let transaction = home.appendingPathComponent(".embedded-update/01234567890123456789012345678901")
            try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
            let receipt = transaction.appendingPathComponent("receipt.json")
            try content.write(to: receipt)
            blocked(home, .unresolvedReservation)
            XCTAssertEqual(try Data(contentsOf: receipt), content)
            try FileManager.default.removeItem(at: receipt)
            blocked(home, .unresolvedReservation)
            XCTAssertTrue(FileManager.default.fileExists(atPath: transaction.path))
        }
    }

    func testEmptyOwnedTransactionRootIsClearAndMalformedRootsAreBlocked() throws {
        let home = try profile()
        let root = home.appendingPathComponent(".embedded-update")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        try BackendUpdateColdStart.requireClear(home: home)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        blocked(home, .unresolvedReservation)
        try FileManager.default.removeItem(at: root)
        try Data("unexpected".utf8).write(to: root)
        blocked(home, .unresolvedReservation)
        XCTAssertEqual(try Data(contentsOf: root), Data("unexpected".utf8))
    }

    func testSymlinkedTransactionRootHomeAndDatabaseAreNeverFollowed() throws {
        let home = try profile()
        let other = try profile()
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".embedded-update"), withDestinationURL: other)
        blocked(home, .unresolvedReservation)
        let link = home.appendingPathComponent("home-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        blocked(link, .unsafeProfile)
        try FileManager.default.removeItem(at: home.appendingPathComponent(".embedded-update"))
        let db = try database(other, sql: "CREATE TABLE update_requests(status TEXT); INSERT INTO update_requests VALUES('done')")
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("harness.db"), withDestinationURL: other.appendingPathComponent("harness.db"))
        blocked(home, .unsafeProfile)
    }

    func testMissingReceiptDoesNotAuthorizeSwappingDatabaseOrModifyItsBytes() throws {
        let home = try profile()
        let db = try database(home, sql: "CREATE TABLE update_requests(status TEXT); INSERT INTO update_requests VALUES('swapping'); PRAGMA user_version=57")
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let path = home.appendingPathComponent("harness.db")
        let before = try Data(contentsOf: path)
        blocked(home, .unresolvedDatabase)
        XCTAssertEqual(try Data(contentsOf: path), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".embedded-update").path))
    }

    func testSQLiteCompanionLinksAreRejectedBeforeOpeningForeignFiles() throws {
        for name in ["harness.db-wal", "harness.db-shm", "harness.db-journal"] {
            let home = try profile()
            let db = try database(home, sql: "CREATE TABLE update_requests(status TEXT); INSERT INTO update_requests VALUES('done')")
            XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
            let outside = try profile().appendingPathComponent("foreign")
            let contents = Data("foreign data".utf8)
            try contents.write(to: outside)
            let companion = home.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: companion, withDestinationURL: outside)
            blocked(home, .unsafeProfile)
            XCTAssertEqual(try Data(contentsOf: outside), contents)
            try FileManager.default.removeItem(at: companion)
            XCTAssertEqual(link(outside.path, companion.path), 0)
            blocked(home, .unsafeProfile)
            XCTAssertEqual(try Data(contentsOf: outside), contents)
        }
    }

    func testCommittedWalSwappingStateIsVisibleWithoutCheckpointing() throws {
        let home = try profile()
        let db = try database(home, sql: "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE update_requests(status TEXT); INSERT INTO update_requests VALUES('queued'); PRAGMA wal_checkpoint(TRUNCATE); UPDATE update_requests SET status='swapping'")
        defer { sqlite3_close(db) }
        let main = home.appendingPathComponent("harness.db")
        let wal = home.appendingPathComponent("harness.db-wal")
        let mainBefore = try Data(contentsOf: main)
        let walBefore = try Data(contentsOf: wal)
        XCTAssertGreaterThan(walBefore.count, 0)
        blocked(home, .unresolvedDatabase)
        XCTAssertEqual(try Data(contentsOf: main), mainBefore)
        XCTAssertEqual(try Data(contentsOf: wal), walBefore)
    }

    func testCheckpointedWALWithoutCompanionsIsClearWithoutChangingMain() throws {
        let home = try profile()
        let writer = try database(home, sql: "PRAGMA journal_mode=WAL; CREATE TABLE update_requests(status TEXT); INSERT INTO update_requests VALUES('done')", cleanWAL: true)
        XCTAssertEqual(sqlite3_close(writer), SQLITE_OK)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["harness.db"])
        let main = home.appendingPathComponent("harness.db")
        let before = try Data(contentsOf: main)
        XCTAssertEqual(before[18], 2)
        XCTAssertEqual(before[19], 2)
        try BackendUpdateColdStart.requireClear(home: home)
        XCTAssertEqual(try Data(contentsOf: main), before)
    }

    func testOrdinaryStatusesAndEarlySchemasAreClearWithoutRecoveryOrMigration() throws {
        for status in ["queued", "awaiting_approval", "checking", "building", "verifying", "done", "rolled_back", "failed", "denied"] {
            let home = try profile()
            let db = try database(home, sql: "CREATE TABLE update_requests(status TEXT); INSERT INTO update_requests VALUES('\(status)'); PRAGMA user_version=57")
            XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
            let path = home.appendingPathComponent("harness.db")
            let before = try Data(contentsOf: path)
            try BackendUpdateColdStart.requireClear(home: home)
            XCTAssertEqual(try Data(contentsOf: path), before)
        }
        let home = try profile()
        let db = try database(home, sql: "CREATE TABLE earlier_schema(value TEXT); PRAGMA user_version=33")
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        try BackendUpdateColdStart.requireClear(home: home)
    }

    func testUnreadableCorruptAndIncompatibleControlStateCannotFallBackToClear() throws {
        for sql in ["PRAGMA user_version=34", "CREATE VIEW update_requests AS SELECT 'done' AS status", "CREATE TABLE update_requests(wrong TEXT)"] {
            let home = try profile()
            let db = try database(home, sql: sql)
            XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
            blocked(home, .inspectionFailed)
        }
        let home = try profile()
        try Data("not a database".utf8).write(to: home.appendingPathComponent("harness.db"))
        blocked(home, .inspectionFailed)
        let busy = try profile()
        let db = try database(busy, sql: "CREATE TABLE update_requests(status TEXT); BEGIN EXCLUSIVE")
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); sqlite3_close(db) }
        blocked(busy, .inspectionFailed)
    }

    func testInvalidControlStatusesBlockAndWritableProfileIsRefused() throws {
        for value in ["NULL", "7", "'unknown'"] {
            let home = try profile()
            let db = try database(home, sql: "CREATE TABLE update_requests(status); INSERT INTO update_requests VALUES(\(value))")
            XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
            blocked(home, .unresolvedDatabase)
        }
        let home = try profile()
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: home.path)
        blocked(home, .unsafeProfile)
    }

    func testNativeStartupBlocksBeforeBackendExecution() async throws {
        let home = try profile()
        let marker = home.appendingPathComponent("entered")
        let executable = home.appendingPathComponent("backend")
        try Data("#!/bin/sh\nif [ \"$1\" = version ]; then\n printf '%s\\n' '{\"backend\":\"zig\",\"version\":\"fixture\",\"commit\":null,\"freshLinuxRuns\":false,\"controlProtocol\":1}'\n exit 0\nfi\nprintf entered > '\(marker.path)'\nexit 1\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let transaction = home.appendingPathComponent(".embedded-update/partial")
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        let backend = BackendProcess(home: home, launch: .zig(binary: executable))
        await backend.start()
        guard case let .failed(message) = backend.state else { return XCTFail("\(backend.state)") }
        XCTAssertTrue(message.contains("unresolved update reservation"))
        XCTAssertNil(backend.pid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(backend.stop())
    }

    func testGenericLaunchRemainsOutsideNativeColdStartGate() async throws {
        let home = try profile()
        let marker = home.appendingPathComponent("entered")
        let executable = home.appendingPathComponent("backend")
        try Data("#!/bin/sh\nprintf entered > '\(marker.path)'\nexit 1\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data("legacy".utf8).write(to: home.appendingPathComponent(".embedded-update"))
        let backend = BackendProcess(home: home, launch: BackendLaunch(executable: executable, arguments: [], directory: nil))
        await backend.start()
        XCTAssertEqual(try Data(contentsOf: marker), Data("entered".utf8))
        XCTAssertNil(backend.pid)
        XCTAssertTrue(backend.stop())
    }
}
