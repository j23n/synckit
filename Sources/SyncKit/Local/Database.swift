import Foundation
#if canImport(SQLCipher)
import SQLCipher
#else
import CSQLCipher
#endif

/// SQLite, or the file system under it, failed: the disk is full, or the file
/// is damaged.
public struct DatabaseError: Error, CustomStringConvertible {
    public let code: Int32
    public let message: String
    public var description: String { "SQLite \(code): \(message)" }
}

/// A value a statement binds or a row holds.
enum SQLValue: Sendable, Equatable {
    case null
    case integer(Int)
    case text(String)
    case blob(Data)

    var int: Int? { if case .integer(let value) = self { value } else { nil } }
    var string: String? { if case .text(let value) = self { value } else { nil } }
    var data: Data? { if case .blob(let value) = self { value } else { nil } }

    init(_ data: Data?) { self = data.map(SQLValue.blob) ?? .null }
}

/// An SQLite file, encrypted by SQLCipher. Used by one actor or task at a time.
final class Database: @unchecked Sendable {
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private var depth = 0
    /// Keeps a second engine from opening the file: each would undo the
    /// other's changes.
    private var lock: Int32 = -1
    /// The destructor that makes SQLite copy what it's given.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// - Parameter key: gives the file's key, 32 bytes, once nobody else can
    ///   open the file. Its parameter says whether the file is new.
    init(url: URL, key: (_ isNew: Bool) throws -> Data) throws {
        lock = open(url.path + "-lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw DatabaseError(code: errno, message: "can't open the lock: \(String(cString: strerror(errno)))") }
        // `deinit` closes everything when this throws.
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            guard errno == EWOULDBLOCK else { throw DatabaseError(code: errno, message: "can't lock: \(String(cString: strerror(errno)))") }
            throw SyncError.inUse
        }
        let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
        let key = try key(size ?? 0 == 0)
        try connect(to: url, key, creating: true)
        try run("PRAGMA journal_mode = WAL")
        // A committed transaction must survive a power cut: a log number may
        // never be used twice.
        try run("PRAGMA synchronous = FULL")
        // On Apple's systems, `fsync` alone leaves data in the drive's cache.
        try run("PRAGMA fullfsync = ON")
        try run("PRAGMA checkpoint_fullfsync = ON")
        // Erased entities leave no readable remains in the file.
        try run("PRAGMA secure_delete = ON")
    }

    /// Only reads a file that another one has open. It sees every transaction
    /// that was committed before a statement, and neither waits for the other.
    init(reading url: URL, key: Data) throws {
        try connect(to: url, key, creating: false)
        try run("PRAGMA query_only = ON")
    }

    deinit { close() }

    private func connect(to url: URL, _ key: Data, creating: Bool) throws {
        let flags = SQLITE_OPEN_READWRITE | (creating ? SQLITE_OPEN_CREATE : 0) | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard status == SQLITE_OK else { throw failure(status) }
        // The last connection to close holds the file for a moment.
        sqlite3_busy_timeout(handle, 5000)
        try unlock(with: key)
    }

    private func unlock(with key: Data) throws {
        // Not through `run`, which keeps the statements it prepares.
        let status = sqlite3_exec(handle, "PRAGMA key = \"x'\(key.hex)'\"", nil, nil, nil)
        guard status == SQLITE_OK else { throw failure(status) }
        // SQLite without encryption ignores the key and says nothing. Better
        // no database than one that anyone can read.
        guard try run("PRAGMA cipher_version").first?.first?.string?.isEmpty == false else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "this SQLite can't encrypt")
        }
        do { try run("SELECT count(*) FROM sqlite_master") } catch let error as DatabaseError where error.code == SQLITE_NOTADB {
            throw SyncError.unreadableCopy
        }
    }

    func close() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements = [:]
        sqlite3_close_v2(handle)
        handle = nil
        if lock >= 0 { Foundation.close(lock) }
        lock = -1
    }

    @discardableResult
    func run(_ sql: String, _ values: SQLValue...) throws -> [[SQLValue]] { try run(sql, values) }

    @discardableResult
    func run(_ sql: String, _ values: [SQLValue]) throws -> [[SQLValue]] {
        let statement = try prepare(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let status: Int32
            switch value {
            case .null: status = sqlite3_bind_null(statement, position)
            case .integer(let number): status = sqlite3_bind_int64(statement, position, Int64(number))
            case .text(let text): status = sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case .blob(let data) where data.isEmpty: status = sqlite3_bind_zeroblob(statement, position, 0)
            case .blob(let data):
                status = data.withUnsafeBytes { sqlite3_bind_blob64(statement, position, $0.baseAddress, UInt64($0.count), Self.transient) }
            }
            guard status == SQLITE_OK else { throw failure(status) }
        }
        var rows: [[SQLValue]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return rows }
            guard status == SQLITE_ROW else { throw failure(status) }
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: .integer(Int(sqlite3_column_int64(statement, column)))
                case SQLITE_TEXT: .text(sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "")
                case SQLITE_BLOB:
                    .blob(sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column))) } ?? Data())
                default: .null
                }
            })
        }
    }

    /// Runs `body` in one transaction. A transaction inside another joins it.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        if depth > 0 { return try body() }
        try run("BEGIN IMMEDIATE")
        depth = 1
        defer { depth = 0 }
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            _ = try? run("ROLLBACK")
            throw error
        }
    }

    var inTransaction: Bool { depth > 0 }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        if let known = statements[sql] { return known }
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard status == SQLITE_OK, let statement else { throw failure(status) }
        statements[sql] = statement
        return statement
    }

    private func failure(_ status: Int32) -> DatabaseError {
        DatabaseError(code: status, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "closed")
    }
}
