import Darwin
import Foundation
import CryptoKit
import HarnessSQLite
import XCTest
@testable import HarnessKit

@MainActor
final class BackendUpdateDatabaseTests: XCTestCase {
    private let schema = "CREATE TABLE update_requests(id TEXT PRIMARY KEY, repo TEXT, branch TEXT, commit_sha TEXT, status TEXT, reason TEXT, flagged_paths TEXT, created_by TEXT, created_at INTEGER, decided_by TEXT, decided_at INTEGER, swapping_at INTEGER, log TEXT)"
    private let insert = "INSERT INTO update_requests VALUES('request', 'repo', 'main', '\(String(repeating: "a", count: 40))', 'verifying', NULL, '[  \"café\", \"é\" ]', 'creator', 42, NULL, NULL, NULL, NULL)"

    private func profile() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-pin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "pin-fixture", code: Int(sqlite3_errcode(database)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))])
        }
    }

    private func database(_ home: URL, sql: String? = nil, cleanWAL: Bool = false) throws -> OpaquePointer {
        var database: OpaquePointer?
        guard sqlite3_open_v2(home.appendingPathComponent("harness.db").path, &database,
                             SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let database else { throw NSError(domain: "pin-open", code: 1) }
        if cleanWAL {
            var persist: Int32 = 0
            guard sqlite3_file_control(database, "main", SQLITE_FCNTL_PERSIST_WAL, &persist) == SQLITE_OK else {
                sqlite3_close(database)
                throw NSError(domain: "pin-persist-wal", code: 1)
            }
        }
        do { try execute(database, sql ?? "\(schema) STRICT; \(insert)") }
        catch { sqlite3_close(database); throw error }
        return database
    }

    private func read(_ home: URL) throws -> BackendUpdateDatabase.Record? {
        try BackendUpdateDatabase.read(home: home, id: "request")
    }

    func testMissingProfileDatabaseAndPinDoNotCreateAnything() throws {
        let home = try profile()
        let missing = home.appendingPathComponent("missing")
        XCTAssertNil(try read(missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertNil(try read(home))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [])
        let connection = try database(home)
        defer { sqlite3_close(connection) }
        XCTAssertNil(try BackendUpdateDatabase.read(home: home, id: "other"))
        XCTAssertNil(try BackendUpdateDatabase.read(home: home, id: "REQUEST"))
    }

    func testFullPinPreservesNullDecisionsAndExactUTF8JSONText() throws {
        let home = try profile()
        let connection = try database(home)
        XCTAssertEqual(sqlite3_close(connection), SQLITE_OK)
        let path = home.appendingPathComponent("harness.db")
        let before = try Data(contentsOf: path)
        let record = try XCTUnwrap(read(home))
        XCTAssertEqual(record.pin.id, "request")
        XCTAssertEqual(record.pin.repo, "repo")
        XCTAssertEqual(record.pin.branch, "main")
        XCTAssertEqual(record.pin.commitSha, String(repeating: "a", count: 40))
        XCTAssertEqual(record.pin.createdBy, "creator")
        XCTAssertEqual(record.pin.createdAt, 42)
        XCTAssertNil(record.pin.decidedBy)
        XCTAssertNil(record.pin.decidedAt)
        XCTAssertEqual(Data(record.pin.flaggedPathsJson.utf8), Data("[  \"café\", \"é\" ]".utf8))
        XCTAssertEqual(record.status, "verifying")
        XCTAssertNil(record.swappingAt)
        XCTAssertEqual(try Data(contentsOf: path), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["harness.db"])
    }

    func testCommittedWALFullPinChangesAreVisibleWithoutCheckpointOrMarker() throws {
        let home = try profile()
        let connection = try database(home, sql: "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; \(schema) STRICT; \(insert); PRAGMA wal_checkpoint(TRUNCATE); UPDATE update_requests SET branch='changed', decided_by='reviewer', decided_at=43, status='swapping', swapping_at=44")
        defer { sqlite3_close(connection) }
        let main = home.appendingPathComponent("harness.db")
        let wal = home.appendingPathComponent("harness.db-wal")
        let mainBefore = try Data(contentsOf: main)
        let walBefore = try Data(contentsOf: wal)
        let record = try XCTUnwrap(read(home))
        XCTAssertEqual(record.pin.branch, "changed")
        XCTAssertEqual(record.pin.decidedBy, "reviewer")
        XCTAssertEqual(record.pin.decidedAt, 43)
        XCTAssertEqual(record.status, "swapping")
        XCTAssertEqual(record.swappingAt, 44)
        XCTAssertEqual(try Data(contentsOf: main), mainBefore)
        XCTAssertEqual(try Data(contentsOf: wal), walBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".embedded-update").path))
    }

    func testCheckpointedWALWithoutCompanionsSupportsFullPinRead() throws {
        let home = try profile()
        let writer = try database(home, sql: "PRAGMA journal_mode=WAL; \(schema) STRICT; \(insert)", cleanWAL: true)
        XCTAssertEqual(sqlite3_close(writer), SQLITE_OK)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["harness.db"])
        let main = home.appendingPathComponent("harness.db")
        let before = try Data(contentsOf: main)
        XCTAssertEqual(before[18], 2)
        XCTAssertEqual(before[19], 2)
        let expected = BackendUpdateDatabase.Record(pin: BackendUpdateWire.Pin(
            id: "request", repo: "repo", branch: "main", commitSha: String(repeating: "a", count: 40),
            createdBy: "creator", createdAt: 42, decidedBy: nil, decidedAt: nil,
            flaggedPathsJson: "[  \"café\", \"é\" ]"), status: "verifying", swappingAt: nil)
        XCTAssertEqual(try read(home), expected)
        XCTAssertEqual(try Data(contentsOf: main), before)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: main)), SHA256.hash(data: before))
    }

    func testLinkedSQLiteUsesRepositoryVersionAndCompileOptions() {
        XCTAssertEqual(String(cString: sqlite3_libversion()), "3.54.1")
        XCTAssertEqual(String(cString: sqlite3_sourceid()), "2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76")
        for option in ["ENABLE_FTS5", "THREADSAFE=1", "DQS=0", "OMIT_LOAD_EXTENSION"] {
            XCTAssertEqual(sqlite3_compileoption_used(option), 1, option)
        }
    }

    func testReadOnlyInspectionRetainsSnapshotThroughConcurrentWALCommit() throws {
        let home = try profile()
        let writer = try database(home, sql: "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; \(schema) STRICT; \(insert); PRAGMA wal_checkpoint(TRUNCATE); UPDATE update_requests SET branch='committed', decided_by='reviewer', decided_at=43, status='swapping', swapping_at=44")
        defer { sqlite3_close(writer) }
        let main = home.appendingPathComponent("harness.db")
        let before = try Data(contentsOf: main)
        let committed = try XCTUnwrap(read(home))
        XCTAssertEqual(committed.pin, BackendUpdateWire.Pin(
            id: "request", repo: "repo", branch: "committed", commitSha: String(repeating: "a", count: 40),
            createdBy: "creator", createdAt: 42, decidedBy: "reviewer", decidedAt: 43,
            flaggedPathsJson: "[  \"café\", \"é\" ]"))
        XCTAssertEqual(committed.status, "swapping")
        XCTAssertEqual(committed.swappingAt, 44)
        try BackendUpdateDatabase.withProfile(home: home) { directory in
            try BackendUpdateDatabase.inspect(directory, home: home) { reader in
                XCTAssertEqual(sqlite3_db_readonly(reader, "main"), 1)
                func branch() throws -> String {
                    let query = try BackendUpdateDatabase.prepare(reader, "SELECT branch FROM update_requests WHERE id='request'")
                    defer { sqlite3_finalize(query) }
                    XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
                    return String(cString: try XCTUnwrap(sqlite3_column_text(query, 0)))
                }
                XCTAssertEqual(try branch(), "committed")
                try execute(writer, "UPDATE update_requests SET branch='latest'")
                XCTAssertEqual(try branch(), "committed")
                XCTAssertEqual(sqlite3_exec(reader, "UPDATE update_requests SET branch='forbidden'", nil, nil, nil), SQLITE_READONLY)
            }
        }
        XCTAssertEqual(try read(home)?.pin.branch, "latest")
        XCTAssertEqual(try Data(contentsOf: main), before)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: main)), SHA256.hash(data: before))
    }

    func testZeroTimestampRemainsAReadValueForOwnerToReject() throws {
        let home = try profile()
        let connection = try database(home)
        try execute(connection, "UPDATE update_requests SET swapping_at=0")
        defer { sqlite3_close(connection) }
        XCTAssertEqual(try read(home)?.swappingAt, 0)
    }

    func testInvalidPinFieldsAndIntegerRangesAreRejected() throws {
        for assignment in ["created_at=NULL", "created_at=-1", "created_at=9007199254740992", "decided_at=-1", "swapping_at=-1", "swapping_at=9007199254740992", "decided_by='reviewer'", "decided_at=1", "flagged_paths='{}'", "commit_sha='wrong'", "repo=char(0)", "status=NULL", "status='unknown'", "repo=CAST(x'80' AS TEXT)"] {
            let home = try profile()
            let connection = try database(home)
            try execute(connection, "UPDATE update_requests SET \(assignment)")
            XCTAssertEqual(sqlite3_close(connection), SQLITE_OK)
            XCTAssertThrowsError(try read(home), assignment)
        }
    }

    func testWrongIntegerAndTextStorageAreRejectedRatherThanCoerced() throws {
        for assignment in ["created_at='bad'", "created_at=1.5", "decided_at='bad', decided_by='reviewer'", "swapping_at=1.5", "repo=x'7265706f'", "flagged_paths=x'5b5d'"] {
            let home = try profile()
            let paddedSchema = schema.replacingOccurrences(of: ", log TEXT)", with: ", log TEXT      )")
            let connection = try database(home, sql: "\(paddedSchema); \(insert); UPDATE update_requests SET \(assignment)")
            XCTAssertEqual(sqlite3_close(connection), SQLITE_OK)
            let path = home.appendingPathComponent("harness.db")
            var bytes = try Data(contentsOf: path)
            let range = try XCTUnwrap(bytes.range(of: Data(paddedSchema.utf8)))
            bytes.replaceSubrange(range, with: Data(schema.replacingOccurrences(of: ", log TEXT)", with: ", log TEXT)STRICT").utf8))
            try bytes.write(to: path)
            XCTAssertThrowsError(try read(home), assignment)
        }
    }

    func testStructuralABIRejectsNonStrictViewsMissingTypesAndWrongPrimaryKeys() throws {
        for sql in ["\(schema); \(insert)", "CREATE VIEW update_requests AS SELECT 1 AS id", schema.replacingOccurrences(of: "repo TEXT", with: "repo ANY") + " STRICT", schema.replacingOccurrences(of: "id TEXT PRIMARY KEY", with: "id TEXT") + " STRICT", schema.replacingOccurrences(of: "branch TEXT", with: "branch TEXT PRIMARY KEY").replacingOccurrences(of: "id TEXT PRIMARY KEY", with: "id TEXT") + " STRICT", schema.replacingOccurrences(of: ", log TEXT", with: "") + " STRICT", schema.replacingOccurrences(of: ", log TEXT", with: ", log TEXT, hidden TEXT GENERATED ALWAYS AS (repo) VIRTUAL") + " STRICT"] {
            let home = try profile()
            let connection = try database(home, sql: sql)
            XCTAssertEqual(sqlite3_close(connection), SQLITE_OK)
            XCTAssertThrowsError(try read(home), sql)
        }
    }

    func testAdditiveOrdinaryColumnsDoNotClaimTerminalWriteCompatibility() throws {
        let home = try profile()
        let connection = try database(home)
        defer { sqlite3_close(connection) }
        try execute(connection, "ALTER TABLE update_requests ADD COLUMN diagnostic TEXT; CREATE TRIGGER prevent_terminal BEFORE UPDATE ON update_requests BEGIN SELECT RAISE(ABORT, 'no'); END")
        XCTAssertNotNil(try read(home))
    }

    func testUnsafeDatabaseCompanionsAndProfileAreRejectedWithoutFollowing() throws {
        for companion in ["harness.db", "harness.db-wal", "harness.db-shm", "harness.db-journal"] {
            let home = try profile()
            let connection = try database(home)
            XCTAssertEqual(sqlite3_close(connection), SQLITE_OK)
            let foreign = try profile().appendingPathComponent("foreign")
            let bytes = Data("untouched".utf8)
            try bytes.write(to: foreign)
            let path = home.appendingPathComponent(companion)
            if companion == "harness.db" { try FileManager.default.removeItem(at: path) }
            try FileManager.default.createSymbolicLink(at: path, withDestinationURL: foreign)
            XCTAssertThrowsError(try read(home))
            XCTAssertEqual(try Data(contentsOf: foreign), bytes)
            try FileManager.default.removeItem(at: path)
            XCTAssertEqual(link(foreign.path, path.path), 0)
            XCTAssertThrowsError(try read(home))
        }
        let home = try profile()
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: home.path)
        XCTAssertThrowsError(try read(home))
    }

    func testCorruptAndBusyDatabaseFailWithoutMutationOrRecovery() throws {
        let corrupt = try profile()
        let path = corrupt.appendingPathComponent("harness.db")
        let bytes = Data("corrupt sqlite".utf8)
        try bytes.write(to: path)
        XCTAssertThrowsError(try read(corrupt))
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        let home = try profile()
        let connection = try database(home)
        try execute(connection, "BEGIN EXCLUSIVE")
        defer { sqlite3_exec(connection, "ROLLBACK", nil, nil, nil); sqlite3_close(connection) }
        XCTAssertThrowsError(try read(home))
    }
}
