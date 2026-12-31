import Darwin
import Foundation
import HarnessSQLite

enum BackendUpdateColdStart {
    enum Failure: LocalizedError, Equatable {
        case unresolvedReservation, unresolvedDatabase, unsafeProfile, inspectionFailed

        var errorDescription: String? {
            switch self {
            case .unresolvedReservation:
                "Native startup is blocked by an unresolved update reservation. Existing data was left in place."
            case .unresolvedDatabase:
                "Native startup is blocked by an interrupted update. Existing data was left in place."
            case .unsafeProfile, .inspectionFailed:
                "Native startup could not verify the local profile for an interrupted update. Existing data was left in place."
            }
        }
    }

    static func requireClear(home: URL) throws {
        _ = try BackendUpdateDatabase.withProfile(home: home) { directory in
            try noReservation(directory)
            _ = try BackendUpdateDatabase.inspect(directory, home: home) { database in
                try inspectStatuses(database)
            }
            try noReservation(directory)
        }
    }

    private static func noReservation(_ home: Int32) throws {
        var attributes = stat()
        if fstatat(home, ".embedded-update", &attributes, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw Failure.inspectionFailed
        }
        guard attributes.st_mode & S_IFMT == S_IFDIR, attributes.st_uid == getuid(), attributes.st_mode & 0o077 == 0 else {
            throw Failure.unresolvedReservation
        }
        let fd = openat(home, ".embedded-update", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unresolvedReservation }
        var opened = stat()
        guard fstat(fd, &opened) == 0, BackendUpdateDatabase.Identity(attributes).matches(opened) else {
            close(fd)
            throw Failure.unresolvedReservation
        }
        guard let directory = fdopendir(fd) else {
            close(fd)
            throw Failure.inspectionFailed
        }
        defer { closedir(directory) }
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw Failure.inspectionFailed }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { throw Failure.unresolvedReservation }
        }
        var final = stat()
        guard fstatat(home, ".embedded-update", &final, AT_SYMLINK_NOFOLLOW) == 0,
              BackendUpdateDatabase.Identity(opened).matches(final) else { throw Failure.unresolvedReservation }
    }

    private static func inspectStatuses(_ database: OpaquePointer) throws {
        let table = try BackendUpdateDatabase.prepare(database, "SELECT type FROM main.sqlite_schema WHERE name = 'update_requests' AND type IN ('table','view')")
        let tableStatus = sqlite3_step(table)
        if tableStatus == SQLITE_ROW {
            guard sqlite3_column_type(table, 0) == SQLITE_TEXT,
                  let kind = sqlite3_column_text(table, 0), String(cString: kind) == "table" else {
                sqlite3_finalize(table)
                throw Failure.inspectionFailed
            }
            sqlite3_finalize(table)
            let query = try BackendUpdateDatabase.prepare(database, "SELECT 1 FROM main.update_requests WHERE status = 'swapping' OR typeof(status) != 'text' OR status NOT IN ('queued','awaiting_approval','checking','building','verifying','swapping','done','rolled_back','failed','denied') LIMIT 1")
            let row = sqlite3_step(query)
            sqlite3_finalize(query)
            if row == SQLITE_ROW { throw Failure.unresolvedDatabase }
            guard row == SQLITE_DONE else { throw Failure.inspectionFailed }
        } else {
            sqlite3_finalize(table)
            guard tableStatus == SQLITE_DONE else { throw Failure.inspectionFailed }
            let version = try BackendUpdateDatabase.prepare(database, "PRAGMA main.user_version")
            let row = sqlite3_step(version)
            let number = sqlite3_column_int64(version, 0)
            sqlite3_finalize(version)
            guard row == SQLITE_ROW, (0..<34).contains(number) else { throw Failure.inspectionFailed }
        }
    }
}
