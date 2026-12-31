import Darwin
import Foundation
import HarnessSQLite

enum BackendUpdateDatabase {
    typealias Failure = BackendUpdateColdStart.Failure

    struct Record: Equatable {
        let pin: BackendUpdateWire.Pin
        let status: String
        let swappingAt: UInt64?
    }

    static func read(home: URL, id: String) throws -> Record? {
        guard (1...128).contains(id.utf8.count), !id.utf8.contains(0) else { throw Failure.inspectionFailed }
        return try withProfile(home: home) { directory in
            try inspect(directory, home: home) { database in
                try requireSchema(database)
                let query = try prepare(database, "SELECT id, repo, branch, commit_sha, created_by, created_at, decided_by, decided_at, flagged_paths, status, swapping_at FROM main.update_requests WHERE CAST(id AS BLOB) = CAST(?1 AS BLOB)")
                defer { sqlite3_finalize(query) }
                let bound = id.utf8CString.withUnsafeBufferPointer {
                    sqlite3_bind_text(query, 1, $0.baseAddress, Int32($0.count - 1), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                guard bound == SQLITE_OK else { throw Failure.inspectionFailed }
                let row = sqlite3_step(query)
                if row == SQLITE_DONE { return nil as Record? }
                guard row == SQLITE_ROW else { throw Failure.inspectionFailed }
                let pin = BackendUpdateWire.Pin(
                    id: try text(query, 0), repo: try text(query, 1), branch: try text(query, 2),
                    commitSha: try text(query, 3), createdBy: try text(query, 4), createdAt: try integer(query, 5),
                    decidedBy: try optionalText(query, 6), decidedAt: try optionalInteger(query, 7),
                    flaggedPathsJson: try text(query, 8))
                try BackendUpdateWire.validatePin(pin)
                let status = try text(query, 9)
                guard ["queued", "awaiting_approval", "checking", "building", "verifying", "swapping", "done", "rolled_back", "failed", "denied"].contains(status) else {
                    throw Failure.inspectionFailed
                }
                let record = Record(pin: pin, status: status, swappingAt: try optionalInteger(query, 10))
                guard sqlite3_step(query) == SQLITE_DONE else { throw Failure.inspectionFailed }
                return record
            } ?? nil
        } ?? nil
    }

    private static func requireSchema(_ database: OpaquePointer) throws {
        let table = try prepare(database, "SELECT 1 FROM pragma_table_list('update_requests') WHERE schema = 'main' AND type = 'table' AND strict = 1")
        defer { sqlite3_finalize(table) }
        guard sqlite3_step(table) == SQLITE_ROW, sqlite3_step(table) == SQLITE_DONE else { throw Failure.inspectionFailed }
        let required = ["id": "TEXT", "repo": "TEXT", "branch": "TEXT", "commit_sha": "TEXT", "status": "TEXT",
                        "reason": "TEXT", "flagged_paths": "TEXT", "created_by": "TEXT", "created_at": "INTEGER",
                        "decided_by": "TEXT", "decided_at": "INTEGER", "swapping_at": "INTEGER", "log": "TEXT"]
        let columns = try prepare(database, "SELECT cid, name, type, pk, hidden FROM pragma_table_xinfo('update_requests', 'main') ORDER BY cid")
        defer { sqlite3_finalize(columns) }
        var found = Set<String>()
        var count: Int64 = 0
        while true {
            let row = sqlite3_step(columns)
            if row == SQLITE_DONE { break }
            guard row == SQLITE_ROW, sqlite3_column_int64(columns, 0) == count,
                  sqlite3_column_int64(columns, 4) == 0 else { throw Failure.inspectionFailed }
            let name = try text(columns, 1)
            let kind = try text(columns, 2)
            let primary = sqlite3_column_int64(columns, 3)
            guard primary == 0 || name == "id" else { throw Failure.inspectionFailed }
            if let expected = required[name] {
                guard found.insert(name).inserted, kind == expected,
                      name != "id" || primary == 1 else { throw Failure.inspectionFailed }
            }
            count += 1
        }
        guard found == Set(required.keys) else { throw Failure.inspectionFailed }
    }

    private static func text(_ query: OpaquePointer, _ column: Int32) throws -> String {
        guard sqlite3_column_type(query, column) == SQLITE_TEXT,
              let bytes = sqlite3_column_text(query, column) else { throw Failure.inspectionFailed }
        let buffer = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(query, column)))
        guard let value = String(bytes: buffer, encoding: .utf8) else { throw Failure.inspectionFailed }
        return value
    }

    private static func optionalText(_ query: OpaquePointer, _ column: Int32) throws -> String? {
        sqlite3_column_type(query, column) == SQLITE_NULL ? nil : try text(query, column)
    }

    private static func integer(_ query: OpaquePointer, _ column: Int32) throws -> UInt64 {
        guard sqlite3_column_type(query, column) == SQLITE_INTEGER else { throw Failure.inspectionFailed }
        let value = sqlite3_column_int64(query, column)
        guard value >= 0, value <= Int64(BackendUpdateWire.maximumInteger) else { throw Failure.inspectionFailed }
        return UInt64(value)
    }

    private static func optionalInteger(_ query: OpaquePointer, _ column: Int32) throws -> UInt64? {
        sqlite3_column_type(query, column) == SQLITE_NULL ? nil : try integer(query, column)
    }

    struct Identity {
        let device: dev_t
        let inode: ino_t

        init(_ value: stat) { device = value.st_dev; inode = value.st_ino }
        func matches(_ value: stat) -> Bool { value.st_dev == device && value.st_ino == inode }
    }

    static func withProfile<Value>(home: URL, _ body: (Int32) throws -> Value) throws -> Value? {
        guard home.isFileURL, !home.path.utf8.contains(0) else { throw Failure.unsafeProfile }
        let directory = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0 {
            if errno == ENOENT { return nil }
            throw Failure.unsafeProfile
        }
        defer { close(directory) }
        var initial = stat()
        guard fstat(directory, &initial) == 0, initial.st_uid == getuid(), initial.st_mode & 0o022 == 0 else {
            throw Failure.unsafeProfile
        }
        let identity = Identity(initial)
        let value = try body(directory)
        var current = stat()
        guard lstat(home.path, &current) == 0, identity.matches(current), current.st_mode & S_IFMT == S_IFDIR,
              current.st_uid == getuid(), current.st_mode & 0o022 == 0 else { throw Failure.unsafeProfile }
        return value
    }

    static func inspect<Value>(_ homeFD: Int32, home: URL, _ body: (OpaquePointer) throws -> Value) throws -> Value? {
        var attributes = stat()
        if fstatat(homeFD, "harness.db", &attributes, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.inspectionFailed
        }
        guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_uid == getuid(), attributes.st_nlink == 1,
              attributes.st_mode & 0o022 == 0 else { throw Failure.unsafeProfile }
        try requireSafeCompanions(homeFD)
        let fd = openat(homeFD, "harness.db", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.inspectionFailed }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, Identity(attributes).matches(opened) else { throw Failure.unsafeProfile }
        var database: OpaquePointer?
        let status = sqlite3_open_v2(home.appendingPathComponent("harness.db").path, &database,
                                     SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard let database else { throw Failure.inspectionFailed }
        let outcome = Result {
            guard status == SQLITE_OK, sqlite3_db_readonly(database, "main") == 1,
                  sqlite3_busy_timeout(database, 100) == SQLITE_OK else { throw Failure.inspectionFailed }
            try requireDatabaseIdentity(database, homeFD: homeFD, identity: Identity(opened))
            try execute(database, "BEGIN")
            return try body(database)
        }
        let cleanup = Result {
            if sqlite3_get_autocommit(database) == 0 {
                try execute(database, "ROLLBACK")
            }
            if status == SQLITE_OK {
                try requireDatabaseIdentity(database, homeFD: homeFD, identity: Identity(opened))
                try requireSafeCompanions(homeFD)
            }
        }
        guard sqlite3_close(database) == SQLITE_OK else { throw Failure.inspectionFailed }
        try cleanup.get()
        return try outcome.get()
    }

    private static func requireSafeCompanions(_ homeFD: Int32) throws {
        for name in ["harness.db-wal", "harness.db-shm", "harness.db-journal"] {
            var attributes = stat()
            if fstatat(homeFD, name, &attributes, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw Failure.inspectionFailed
            }
            guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_uid == getuid(), attributes.st_nlink == 1,
                  attributes.st_mode & 0o022 == 0 else { throw Failure.unsafeProfile }
        }
    }

    private static func requireDatabaseIdentity(_ database: OpaquePointer, homeFD: Int32, identity: Identity) throws {
        var current = stat()
        var moved: Int32 = -1
        guard fstatat(homeFD, "harness.db", &current, AT_SYMLINK_NOFOLLOW) == 0, identity.matches(current),
              current.st_mode & S_IFMT == S_IFREG, current.st_uid == getuid(), current.st_nlink == 1,
              current.st_mode & 0o022 == 0,
              sqlite3_file_control(database, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK, moved == 0 else {
            throw Failure.unsafeProfile
        }
    }

    static func prepare(_ database: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &query, nil) == SQLITE_OK, let query else {
            if let query { sqlite3_finalize(query) }
            throw Failure.inspectionFailed
        }
        return query
    }

    static func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.inspectionFailed }
    }
}
