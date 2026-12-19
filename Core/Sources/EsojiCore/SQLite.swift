import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLValue: Sendable, Equatable {
    case null, int(Int64), real(Double), text(String), blob(Data)
}

public protocol SQLBindable { var sqlValue: SQLValue { get } }
extension Int: SQLBindable { public var sqlValue: SQLValue { .int(Int64(self)) } }
extension Int64: SQLBindable { public var sqlValue: SQLValue { .int(self) } }
extension Double: SQLBindable { public var sqlValue: SQLValue { .real(self) } }
extension String: SQLBindable { public var sqlValue: SQLValue { .text(self) } }
extension Bool: SQLBindable { public var sqlValue: SQLValue { .int(self ? 1 : 0) } }
extension Data: SQLBindable { public var sqlValue: SQLValue { .blob(self) } }
extension SQLValue: SQLBindable { public var sqlValue: SQLValue { self } }
extension Optional: SQLBindable where Wrapped: SQLBindable {
    public var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

public struct SQLError: Error, CustomStringConvertible { public let description: String }

/// One row, read by column name.
public struct Row: Sendable {
    public let values: [String: SQLValue]
    public func string(_ k: String) -> String? { if case .text(let s) = values[k] { return s }; return nil }
    public func int(_ k: String) -> Int? {
        switch values[k] { case .int(let i): return Int(i); case .real(let d): return Int(d); default: return nil }
    }
    public func double(_ k: String) -> Double? {
        switch values[k] { case .real(let d): return d; case .int(let i): return Double(i); default: return nil }
    }
    public func data(_ k: String) -> Data? { if case .blob(let d) = values[k] { return d }; return nil }
}

/// The current row of a statement being stepped, read by column number without copying (loading 38k vectors).
public struct Cursor {
    let st: OpaquePointer?
    public func isNull(_ i: Int32) -> Bool { sqlite3_column_type(st, i) == SQLITE_NULL }
    public func int(_ i: Int32) -> Int? { isNull(i) ? nil : Int(sqlite3_column_int64(st, i)) }
    public func double(_ i: Int32) -> Double? { isNull(i) ? nil : sqlite3_column_double(st, i) }
    public func string(_ i: Int32) -> String? {
        guard let p = sqlite3_column_text(st, i) else { return nil }
        return String(cString: p)
    }
    /// The blob's bytes, valid only inside the callback.
    public func blob(_ i: Int32) -> UnsafeRawBufferPointer? {
        guard let p = sqlite3_column_blob(st, i) else { return nil }
        return UnsafeRawBufferPointer(start: p, count: Int(sqlite3_column_bytes(st, i)))
    }
}

/// Small SQLite handle. Not thread-safe: use one per thread or actor.
public final class SQLite {
    private(set) var handle: OpaquePointer?

    public init(path: String, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        guard sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw SQLError(description: "open \(path): \(msg)")
        }
        sqlite3_busy_timeout(handle, 30_000)
    }
    deinit { sqlite3_close(handle) }

    var errorMessage: String { String(cString: sqlite3_errmsg(handle)) }

    public func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? errorMessage
            sqlite3_free(err)
            throw SQLError(description: msg)
        }
    }

    private func prepare(_ sql: String, _ args: [SQLBindable]) throws -> OpaquePointer? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &st, nil) == SQLITE_OK else {
            throw SQLError(description: "\(errorMessage) in: \(sql.prefix(200))")
        }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a.sqlValue {
            case .null: sqlite3_bind_null(st, idx)
            case .int(let v): sqlite3_bind_int64(st, idx, v)
            case .real(let v): sqlite3_bind_double(st, idx, v)
            case .text(let v): sqlite3_bind_text(st, idx, v, -1, SQLITE_TRANSIENT)
            case .blob(let v): _ = v.withUnsafeBytes { sqlite3_bind_blob(st, idx, $0.baseAddress, Int32(v.count), SQLITE_TRANSIENT) }
            }
        }
        return st
    }

    @discardableResult
    public func run(_ sql: String, _ args: SQLBindable...) throws -> Int64 { try run(sql, args) }

    @discardableResult
    public func run(_ sql: String, _ args: [SQLBindable]) throws -> Int64 {
        let st = try prepare(sql, args)
        defer { sqlite3_finalize(st) }
        let rc = sqlite3_step(st)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw SQLError(description: "\(errorMessage) in: \(sql.prefix(200))") }
        return sqlite3_last_insert_rowid(handle)
    }

    /// Rows changed by the last INSERT, UPDATE or DELETE.
    public var changes: Int { Int(sqlite3_changes(handle)) }

    public func query(_ sql: String, _ args: SQLBindable...) throws -> [Row] { try query(sql, args) }

    public func query(_ sql: String, _ args: [SQLBindable]) throws -> [Row] {
        var rows: [Row] = []
        let st = try prepare(sql, args)
        defer { sqlite3_finalize(st) }
        let n = sqlite3_column_count(st)
        let names = (0..<n).map { String(cString: sqlite3_column_name(st, $0)) }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SQLError(description: errorMessage) }
            var vals: [String: SQLValue] = [:]
            for i in 0..<n {
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: vals[names[Int(i)]] = .int(sqlite3_column_int64(st, i))
                case SQLITE_FLOAT: vals[names[Int(i)]] = .real(sqlite3_column_double(st, i))
                case SQLITE_TEXT: vals[names[Int(i)]] = .text(String(cString: sqlite3_column_text(st, i)))
                case SQLITE_BLOB:
                    let len = Int(sqlite3_column_bytes(st, i))
                    vals[names[Int(i)]] = .blob(len > 0 ? Data(bytes: sqlite3_column_blob(st, i), count: len) : Data())
                default: vals[names[Int(i)]] = .null
                }
            }
            rows.append(Row(values: vals))
        }
        return rows
    }

    /// Steps through the rows without building dictionaries.
    public func each(_ sql: String, _ args: [SQLBindable] = [], _ body: (Cursor) throws -> Void) throws {
        let st = try prepare(sql, args)
        defer { sqlite3_finalize(st) }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SQLError(description: errorMessage) }
            try body(Cursor(st: st))
        }
    }

    public func scalarInt(_ sql: String, _ args: SQLBindable...) -> Int {
        var out = 0
        try? each(sql, args) { out = $0.int(0) ?? 0 }
        return out
    }

    public func columns(_ table: String) -> [String] {
        ((try? query("PRAGMA table_info(\(table))")) ?? []).compactMap { $0.string("name") }
    }

    public func tables() -> Set<String> {
        Set(((try? query("SELECT name FROM sqlite_master WHERE type='table'")) ?? []).compactMap { $0.string("name") })
    }

    public func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do { try body(); try exec("COMMIT") } catch { try? exec("ROLLBACK"); throw error }
    }

    /// One statement compiled once and run many times (tens of thousands of rows in one transaction).
    public func statement(_ sql: String) throws -> Statement {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &st, nil) == SQLITE_OK else {
            throw SQLError(description: "\(errorMessage) in: \(sql.prefix(200))")
        }
        return Statement(db: self, st: st)
    }
}

/// A compiled statement (SQLite.statement). Not thread-safe, like its SQLite.
public final class Statement {
    private let db: SQLite
    private let st: OpaquePointer?

    fileprivate init(db: SQLite, st: OpaquePointer?) { self.db = db; self.st = st }
    deinit { sqlite3_finalize(st) }

    /// Binds `args` and steps once (an INSERT, UPDATE or DELETE).
    public func run(_ args: [SQLBindable]) throws {
        sqlite3_reset(st)
        sqlite3_clear_bindings(st)
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a.sqlValue {
            case .null: sqlite3_bind_null(st, idx)
            case .int(let v): sqlite3_bind_int64(st, idx, v)
            case .real(let v): sqlite3_bind_double(st, idx, v)
            case .text(let v): sqlite3_bind_text(st, idx, v, -1, SQLITE_TRANSIENT)
            case .blob(let v): _ = v.withUnsafeBytes { sqlite3_bind_blob(st, idx, $0.baseAddress, Int32(v.count), SQLITE_TRANSIENT) }
            }
        }
        let rc = sqlite3_step(st)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw SQLError(description: db.errorMessage) }
    }

    public func run(_ args: SQLBindable...) throws { try run(args) }
}
