import Foundation
import SQLite3

/// Minimal SQLite3 wrapper used by MediaLibrary. No third-party dependencies:
/// links against the system libsqlite3 through the SQLite3 module.
public enum SQLiteError: LocalizedError {
    case open(String)
    case prepare(String)
    case step(String)
    case execute(String)
    case bind(String)

    public var errorDescription: String? {
        switch self {
        case .open(let message): return "SQLite open failed: " + message
        case .prepare(let message): return "SQLite prepare failed: " + message
        case .step(let message): return "SQLite step failed: " + message
        case .execute(let message): return "SQLite execute failed: " + message
        case .bind(let message): return "SQLite bind failed: " + message
        }
    }
}

/// A dynamically typed SQLite value used for binding and reading rows.
public enum SQLiteValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    public var intValue: Int64? {
        switch self {
        case .integer(let value): return value
        // SQLite may store an out-of-range number in an INTEGER-affinity column as REAL.
        case .real(let value): return Int64(exactly: value.rounded(.towardZero))
        case .text(let value): return Int64(value)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .integer(let value): return Double(value)
        case .real(let value): return value
        case .text(let value): return Double(value)
        default: return nil
        }
    }

    public var stringValue: String? {
        switch self {
        case .text(let value): return value
        case .integer(let value): return String(value)
        case .real(let value): return String(value)
        default: return nil
        }
    }

    public var boolValue: Bool? { intValue.map { $0 != 0 } }
    public var dataValue: Data? { if case .blob(let data) = self { return data }; return nil }

    public static func date(_ date: Date?) -> SQLiteValue {
        guard let date else { return .null }
        return .real(date.timeIntervalSince1970)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A prepared statement with typed binding and row access.
public final class SQLiteStatement {
    private let database: OpaquePointer
    private var statement: OpaquePointer?
    private let columnNames: [String]

    init(database: OpaquePointer, sql: String) throws {
        self.database = database
        var handle: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &handle, nil)
        guard result == SQLITE_OK, let handle else {
            let message = String(cString: sqlite3_errmsg(database))
            throw SQLiteError.prepare(message)
        }
        self.statement = handle
        var names: [String] = []
        let count = sqlite3_column_count(handle)
        for index in 0..<count {
            names.append(String(cString: sqlite3_column_name(handle, index)))
        }
        self.columnNames = names
    }

    deinit {
        if let statement { sqlite3_finalize(statement) }
    }

    var virtualMachineSteps: Int { Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0)) }

    public var columnCount: Int { columnNames.count }
    public func columnName(_ index: Int) -> String { columnNames[index] }
    public var columnNamesList: [String] { columnNames }

    public func bind(_ values: [SQLiteValue]) throws {
        guard let statement else { throw SQLiteError.bind("statement finalized") }
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .null:
                sqlite3_bind_null(statement, index)
            case .integer(let number):
                sqlite3_bind_int64(statement, index, number)
            case .real(let number):
                sqlite3_bind_double(statement, index, number)
            case .text(let text):
                sqlite3_bind_text(statement, index, text, -1, SQLITE_TRANSIENT)
            case .blob(let data):
                data.withUnsafeBytes { buffer in
                    _ = sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
                }
            }
        }
    }

    /// Returns true when a row is available, false when done.
    public func step() throws -> Bool {
        guard let statement else { throw SQLiteError.step("statement finalized") }
        let result = sqlite3_step(statement)
        switch result {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default:
            let message = String(cString: sqlite3_errmsg(database))
            throw SQLiteError.step(message)
        }
    }

    public func reset() {
        if let statement { sqlite3_reset(statement) }
    }

    public func value(at index: Int32) -> SQLiteValue {
        guard let statement else { return .null }
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            if let pointer = sqlite3_column_text(statement, index) {
                return .text(String(cString: pointer))
            }
            return .text("")
        case SQLITE_BLOB:
            if let pointer = sqlite3_column_blob(statement, index) {
                let length = Int(sqlite3_column_bytes(statement, index))
                return .blob(Data(bytes: pointer, count: length))
            }
            return .blob(Data())
        default:
            return .null
        }
    }

    public func value(named name: String) -> SQLiteValue {
        guard let index = columnNames.firstIndex(of: name) else { return .null }
        return value(at: Int32(index))
    }

    public var row: [String: SQLiteValue] {
        var result: [String: SQLiteValue] = [:]
        for index in 0..<columnNames.count {
            result[columnNames[index]] = value(at: Int32(index))
        }
        return result
    }
}

/// Small synchronous SQLite3 database wrapper (thread-confined to its owner).
public final class SQLiteDatabase {
    public let path: String
    let openedForReading: Bool
    private var handle: OpaquePointer?
    private let queue = DispatchQueue(label: "app.flayer.library.sqlite")

    public init(path: String, readOnly: Bool = false, createIfMissing: Bool = true) throws {
        self.path = path
        self.openedForReading = readOnly
        var connection: OpaquePointer?
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | (createIfMissing ? SQLITE_OPEN_CREATE : 0)
        let flags = access | SQLITE_OPEN_FULLMUTEX | (createIfMissing ? 0 : SQLITE_OPEN_NOFOLLOW)
        let result = sqlite3_open_v2(path, &connection, flags, nil)
        guard result == SQLITE_OK, let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let connection { sqlite3_close(connection) }
            throw SQLiteError.open(message)
        }
        self.handle = connection
        sqlite3_busy_timeout(connection, 2000)
        // SQLite can fall back to read-only even when opened with SQLITE_OPEN_READWRITE.
        if !readOnly, sqlite3_db_readonly(connection, "main") == 0 {
            try execute("PRAGMA journal_mode=WAL;")
            try execute("PRAGMA synchronous=NORMAL;")
        }
        try execute("PRAGMA foreign_keys=ON;")
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    public func close() {
        if let handle {
            sqlite3_close(handle)
            self.handle = nil
        }
    }

    private func errorMessage() -> String {
        guard let handle else { return "database closed" }
        return String(cString: sqlite3_errmsg(handle))
    }

    public func execute(_ sql: String) throws {
        guard let handle else { throw SQLiteError.execute("database closed") }
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        if result != SQLITE_OK {
            let message = errorPointer.map { String(cString: $0) } ?? errorMessage()
            if let errorPointer { sqlite3_free(errorPointer) }
            throw SQLiteError.execute(message)
        }
    }

    typealias ScalarCallback = @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Void

    /// No capture, database access or schema-level execution. A caller owns the connection
    /// on which it installs its domain-specific scalar functions.
    func registerDirectScalar(_ name: String, arity: Int32, _ callback: ScalarCallback) throws {
        guard let handle else { throw SQLiteError.prepare("database closed") }
        let rc = sqlite3_create_function_v2(handle, name, arity, SQLITE_UTF8 | SQLITE_DIRECTONLY, nil,
                                           callback, nil, nil, nil)
        guard rc == SQLITE_OK else { throw SQLiteError.prepare(errorMessage()) }
    }

    static func returnText(_ value: String, to context: OpaquePointer?) {
        sqlite3_result_text(context, value, -1, SQLITE_TRANSIENT)
    }

    public func prepare(_ sql: String) throws -> SQLiteStatement {
        guard let handle else { throw SQLiteError.prepare("database closed") }
        return try SQLiteStatement(database: handle, sql: sql)
    }

    /// Runs a statement that does not return rows.
    @discardableResult
    public func run(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> Int {
        let statement = try prepare(sql)
        try statement.bind(bindings)
        while try statement.step() {}
        return changes
    }

    /// Runs a query returning rows as dictionaries.
    public func query(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        let statement = try prepare(sql)
        try statement.bind(bindings)
        var rows: [[String: SQLiteValue]] = []
        while try statement.step() {
            rows.append(statement.row)
        }
        return rows
    }

    public func scalarInt(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> Int64? {
        let rows = try query(sql, bindings)
        return rows.first?.values.compactMap(\.intValue).first
    }

    public func scalarString(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> String? {
        let rows = try query(sql, bindings)
        return rows.first?.values.compactMap(\.stringValue).first
    }

    public var changes: Int {
        guard let handle else { return 0 }
        return Int(sqlite3_changes(handle))
    }

    /// PRAGMA data_version changes for commits by *other* connections; the per-connection
    /// total also sees writes made by this instance. Neither requires scanning the catalog.
    struct ObservationStamp: Equatable { let peer: Int64; let own: Int64 }
    func observationStamp() throws -> ObservationStamp {
        guard let handle, let peer = try scalarInt("PRAGMA data_version") else { throw SQLiteError.execute("database unavailable") }
        return ObservationStamp(peer:peer,own:sqlite3_total_changes64(handle))
    }

    public var lastInsertRowID: Int64 {
        guard let handle else { return 0 }
        return sqlite3_last_insert_rowid(handle)
    }

    public var userVersion: Int32 {
        get {
            (try? scalarInt("PRAGMA user_version;")).map { Int32($0) } ?? 0
        }
        set {
            try? execute("PRAGMA user_version = \(newValue);")
        }
    }

    public func tableExists(_ name: String) -> Bool {
        (try? scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?", [.text(name)])) ?? 0 > 0
    }

    public func columnExists(_ column: String, in table: String) -> Bool {
        guard let rows = try? query("PRAGMA table_info(\(table));") else { return false }
        return rows.contains { $0["name"]?.stringValue == column }
    }

    /// Runs a transaction, rolling back on error.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            let value = try body()
            try execute("COMMIT;")
            return value
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        try queue.sync(execute: body)
    }
}
