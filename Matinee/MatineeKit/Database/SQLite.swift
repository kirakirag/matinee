import Foundation
import SQLite3

public struct SQLiteError: LocalizedError, CustomStringConvertible {
    public let code: Int32
    public let message: String
    public var description: String { "SQLite \(code): \(message)" }
    public var errorDescription: String? { description }
}

/// A value bound to a `?` parameter. SQL is never built from strings; values always go through here.
enum SQLValue {
    case text(String), int(Int), real(Double), vector([Float]), null
}

/// A Swift value that can be bound as it is; nil binds NULL.
protocol SQLConvertible { var sql: SQLValue { get } }
extension String: SQLConvertible { var sql: SQLValue { .text(self) } }
extension Int: SQLConvertible { var sql: SQLValue { .int(self) } }
extension Bool: SQLConvertible { var sql: SQLValue { .int(self ? 1 : 0) } }
extension Double: SQLConvertible { var sql: SQLValue { .real(self) } }
extension Date: SQLConvertible { var sql: SQLValue { .real(timeIntervalSince1970) } }
extension [Float]: SQLConvertible { var sql: SQLValue { .vector(self) } }
extension (any SQLConvertible)? { var sql: SQLValue { self?.sql ?? .null } }

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One SQLite connection. Not thread-safe on its own; `Store` serialises access.
final class SQLite {
    private let db: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]

    init(path: String, readOnlyCopy: Bool = false) throws {
        var handle: OpaquePointer?
        var access = readOnlyCopy ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        var filename = path
        // A standalone backup can retain WAL mode without its sidecars. Mark only such copies
        // immutable so SQLite won't try to create those files. A real WAL must still be read.
        if readOnlyCopy, !FileManager.default.fileExists(atPath: path + "-wal"),
           !FileManager.default.fileExists(atPath: path + "-journal") {
            filename = URL(filePath: path).absoluteString + "?immutable=1"
            access |= SQLITE_OPEN_URI
        }
        let rc = sqlite3_open_v2(filename, &handle, access | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close_v2(handle)
            throw SQLiteError(code: rc, message: message)
        }
        db = handle
    }

    deinit {
        for stmt in statements.values { sqlite3_finalize(stmt) }
        sqlite3_close_v2(db)
    }

    /// One-time migration SQL can contain multiple statements. Keep it out of the prepared statement cache.
    func executeScript(_ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw error(rc) }
    }

    func execute(_ sql: String, _ values: (any SQLConvertible)?...) throws { try execute(sql, values.map(\.sql)) }

    func query<T>(_ sql: String, _ values: (any SQLConvertible)?..., row: (Row) throws -> T) throws -> [T] {
        try query(sql, values.map(\.sql), row: row)
    }

    func execute(_ sql: String, _ binds: [SQLValue]) throws { try forEachRow(sql, binds) { _ in } }

    func query<T>(_ sql: String, _ binds: [SQLValue], row: (Row) throws -> T) throws -> [T] {
        var out: [T] = []
        try forEachRow(sql, binds) { out.append(try row($0)) }
        return out
    }

    func forEachRow(_ sql: String, _ binds: [SQLValue] = [], _ body: (Row) throws -> Void) throws {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_reset(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return }
            guard rc == SQLITE_ROW else { throw error(rc) }
            try body(Row(stmt: stmt))
        }
    }

    /// A consistent private copy, including changes in the write-ahead log. Used for old-schema exports.
    func backup(to copy: SQLite) throws {
        guard let backup = sqlite3_backup_init(copy.db, "main", db, "main") else {
            throw copy.error(sqlite3_errcode(copy.db))
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE else { throw copy.error(step) }
        guard finish == SQLITE_OK else { throw copy.error(finish) }
    }

    func transaction<T>(readOnly: Bool = false, _ body: () throws -> T) throws -> T {
        try execute(readOnly ? "BEGIN" : "BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Cached prepared statement, reset and with `binds` applied.
    private func prepare(_ sql: String, _ binds: [SQLValue]) throws -> OpaquePointer {
        let stmt: OpaquePointer
        if let cached = statements[sql] {
            stmt = cached
        } else {
            var p: OpaquePointer?
            let rc = sqlite3_prepare_v3(db, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &p, nil)
            guard rc == SQLITE_OK, let p else { throw error(rc) }
            statements[sql] = p
            stmt = p
        }
        sqlite3_clear_bindings(stmt)
        for (i, value) in binds.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32 = switch value {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .int(let n): sqlite3_bind_int64(stmt, idx, Int64(n))
            case .real(let d): sqlite3_bind_double(stmt, idx, d)
            case .vector(let values):
                values.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
            case .null: sqlite3_bind_null(stmt, idx)
            }
            guard rc == SQLITE_OK else { throw error(rc) }
        }
        return stmt
    }

    private func error(_ rc: Int32) -> SQLiteError {
        SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(db)))
    }

    struct Row {
        let stmt: OpaquePointer
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        func int(_ i: Int32) -> Int? { isNull(i) ? nil : Int(sqlite3_column_int64(stmt, i)) }
        func real(_ i: Int32) -> Double? { isNull(i) ? nil : sqlite3_column_double(stmt, i) }
        func bool(_ i: Int32) -> Bool? { int(i).map { $0 != 0 } }
        func date(_ i: Int32) -> Date? { real(i).map(Date.init(timeIntervalSince1970:)) }
        /// Copy the SQLite-owned bytes directly into aligned storage before stepping to the next row.
        func vector(_ i: Int32) -> [Float]? {
            guard let bytes = sqlite3_column_blob(stmt, i) else { return nil }
            let count = Int(sqlite3_column_bytes(stmt, i)) / MemoryLayout<Float>.stride
            return Array(unsafeUninitializedCapacity: count) { buffer, initialized in
                let destination = UnsafeMutableRawBufferPointer(buffer)
                destination.copyMemory(from: UnsafeRawBufferPointer(start: bytes, count: destination.count))
                initialized = count
            }
        }
    }
}
