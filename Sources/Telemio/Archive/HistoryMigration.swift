import Darwin
import Foundation
import SQLite3

/// Short-lived private connections. A process death leaves either a complete
/// staged generation or a rollback journal that SQLite recovers on open.
final class HistoryDatabase {
    enum Value {
        case text(String), int(Int), real(Double), bytes(Data)
    }
    private let db: OpaquePointer

    init(file: URL, create: Bool) throws {
        guard file.isFileURL else { throw HistoryFailure.invalid }
        let folder = file.deletingLastPathComponent()
        if create {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid()
        else { throw HistoryFailure.missing }
        for suffix in ["", "-journal", "-wal", "-shm"] {
            let path = file.path + suffix
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                    throw HistoryFailure.invalid
                }
            } else if errno != ENOENT { throw HistoryFailure.invalid }
            else if suffix.isEmpty && !create { throw HistoryFailure.missing }
        }
        // Precreate the file with owner-only permissions, before SQLite can
        // issue its first write or derive a journal's file mode.
        let fd = Darwin.open(file.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT : 0), 0o600)
        guard fd >= 0 else { throw HistoryFailure.missing }
        defer { Darwin.close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), fchmod(fd, 0o600) == 0
        else { throw HistoryFailure.invalid }

        var connection: OpaquePointer?
        // URL normalization on macOS can reintroduce /var in place of /private/var.
        // Obtain the absolute path of the already validated, owner-only file.
        var canonical = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &canonical) == 0 else { throw HistoryFailure.invalid }
        let result = sqlite3_open_v2(canonical, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard result == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw HistoryFailure.database(result)
        }
        db = connection
        sqlite3_busy_timeout(db, 2000)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 12 * 1024 * 1024)
        try execute("PRAGMA trusted_schema=OFF")
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA secure_delete=ON")
        try execute("PRAGMA journal_mode=DELETE")
        try execute("PRAGMA synchronous=FULL")
        try execute("PRAGMA temp_store=MEMORY")
        let version = try integer("PRAGMA user_version")
        guard version == 1 || version == 0 && create else { throw HistoryFailure.invalid }
        if version == 0 {
            try transaction {
                guard try integer("SELECT count(*) FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%'") == 0
                else { throw HistoryFailure.invalid }
                try execute("CREATE TABLE metadata(tag BLOB NOT NULL)")
                try execute("""
                    CREATE TABLE generations(
                        source TEXT NOT NULL, generation TEXT NOT NULL, payload BLOB NOT NULL,
                        PRIMARY KEY(source, generation)
                    ) WITHOUT ROWID
                    """)
                try execute("""
                    CREATE TABLE charts(
                        source TEXT NOT NULL, generation TEXT NOT NULL,
                        track INTEGER NOT NULL, stride INTEGER NOT NULL,
                        start REAL NOT NULL, finish REAL NOT NULL, scene REAL NOT NULL, payload BLOB NOT NULL,
                        PRIMARY KEY(source, generation, track, stride, start),
                        FOREIGN KEY(source, generation) REFERENCES generations(source, generation) ON DELETE CASCADE
                    ) WITHOUT ROWID
                    """)
                try execute("PRAGMA user_version=1")
            }
        }
    }

    deinit { sqlite3_close(db) }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func execute(_ sql: String, _ args: [Value] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var stmt: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard code == SQLITE_OK, let stmt else { throw HistoryFailure.database(code) }
        defer { sqlite3_finalize(stmt) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, arg) in args.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch arg {
            case .text(let s): rc = sqlite3_bind_text(stmt, index, s, -1, copy)
            case .int(let n): rc = sqlite3_bind_int64(stmt, index, Int64(n))
            case .real(let d): rc = sqlite3_bind_double(stmt, index, d)
            case .bytes(let b):
                guard b.count <= 10 * 1024 * 1024 else { throw HistoryFailure.oversized }
                rc = b.withUnsafeBytes { ptr in sqlite3_bind_blob(stmt, index, ptr.baseAddress, Int32(ptr.count), copy) }
            }
            guard rc == SQLITE_OK else { throw HistoryFailure.database(rc) }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return }
            guard rc == SQLITE_ROW else { throw HistoryFailure.database(rc) }
            try row(stmt)
        }
    }

    func integer(_ sql: String, _ args: [Value] = []) throws -> Int {
        var value: Int?
        try execute(sql, args) { value = Int(sqlite3_column_int64($0, 0)) }
        guard let value else { throw HistoryFailure.invalid }
        return value
    }

    static func bytes(_ stmt: OpaquePointer, _ column: Int32 = 0) throws -> Data {
        guard let data = sqlite3_column_blob(stmt, column) else { throw HistoryFailure.invalid }
        return Data(bytes: data, count: Int(sqlite3_column_bytes(stmt, column)))
    }

    static func text(_ stmt: OpaquePointer, _ column: Int32) throws -> String {
        guard let chars = sqlite3_column_text(stmt, column) else { throw HistoryFailure.invalid }
        let value = String(cString: chars)
        guard value.utf8.count == Int(sqlite3_column_bytes(stmt, column)) else { throw HistoryFailure.invalid }
        return value
    }
}
