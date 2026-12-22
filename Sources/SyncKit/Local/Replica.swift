import Automerge
import Foundation

/// An entity as this device holds it.
struct StoredEntity {
    struct Mark: Codable, Equatable {
        var tombstone: Tombstone
        /// Whether a log carried it, this device's or another's.
        var isSent: Bool
    }

    let id: EntityID
    let document: Document
    /// The document's heads when everything up to them had gone into a log.
    /// `nil` sends all of it.
    var published: Data?
    /// The last of this device's own logs that carried changes to it.
    var sentIn = 0
    var marks: [Mark] = []

    var heads: Set<ChangeHash> { document.heads() }
    var publishedHeads: Set<ChangeHash> { published?.heads() ?? [] }

    /// Whether people who deleted it had, between them, seen all of it
    /// (docs/FORMAT.md, "Deleting").
    var isDead: Bool {
        guard !marks.isEmpty else { return false }
        return heads.isSubset(of: marks.reduce(into: Set<ChangeHash>()) { $0.formUnion($1.tombstone.heads.heads() ?? []) })
    }

    var isUnsent: Bool { heads != publishedHeads || marks.contains { !$0.isSent } }

    /// The blobs its fields refer to, with the values that lost to another
    /// device's at the same time.
    var references: Set<BlobReference> {
        var result = Set<BlobReference>()
        for key in document.keys(obj: .ROOT) where key.hasPrefix(BlobReference.fieldPrefix) {
            for case .Scalar(.String(let text)) in (try? document.getAll(obj: .ROOT, key: key)) ?? [] {
                if let reference = BlobReference(text) { result.insert(reference) }
            }
        }
        return result
    }

    mutating func add(_ tombstones: [Tombstone], sent: Bool) {
        for tombstone in tombstones {
            if let index = marks.firstIndex(where: { $0.tombstone == tombstone }) { marks[index].isSent = marks[index].isSent || sent }
            else { marks.append(Mark(tombstone: tombstone, isSent: sent)) }
        }
    }
}

/// This device's copy of the vault: the entities, the outbox and the state,
/// in one SQLite file, so each step is saved whole or not at all.
final class Replica: @unchecked Sendable {
    private let database: Database
    let url: URL
    private(set) var state: SyncState

    init(url: URL) throws {
        self.url = url
        database = try Database(url: url)
        for table in [
            "meta (key TEXT PRIMARY KEY, value BLOB)",
            // `noted`: how far this device had read when it noted that the
            // entity is dead, for erasing it.
            """
            entities (id TEXT PRIMARY KEY, kind TEXT, document BLOB, published BLOB, sent INTEGER, marks BLOB,
                      dead INTEGER, unsent INTEGER, noted BLOB) WITHOUT ROWID
            """,
            // The random names of erased entities. Kept for good, so that an old
            // snapshot or log can't bring one back.
            "erased (name BLOB PRIMARY KEY) WITHOUT ROWID",
            "refs (entity TEXT, blob TEXT, PRIMARY KEY (entity, blob)) WITHOUT ROWID",
            // Blobs that nothing refers to any more. `noted` as above.
            "dropped (blob TEXT PRIMARY KEY, noted BLOB) WITHOUT ROWID",
            // Dropped blobs that something refers to again. Another device may
            // still delete them from the store. `noted` as above.
            "restored (blob TEXT PRIMARY KEY, noted BLOB) WITHOUT ROWID",
            // Operations that build on logs of a device whose addition lost,
            // and that may count again (``WaitingOperation``).
            "waiting (id INTEGER PRIMARY KEY, record BLOB)",
            "outbox (number INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE, body BLOB)",
            // Every valid keyring version seen.
            "keyrings (vault TEXT, name TEXT, object BLOB, PRIMARY KEY (vault, name)) WITHOUT ROWID",
            // Blobs still to go up, and their next chunk.
            "uploads (blob TEXT PRIMARY KEY, next INTEGER) WITHOUT ROWID",
        ] { try database.run("CREATE TABLE IF NOT EXISTS " + table) }
        try database.run("CREATE INDEX IF NOT EXISTS unsent ON entities (id) WHERE unsent = 1")
        try database.run("CREATE INDEX IF NOT EXISTS dead ON entities (id) WHERE dead = 1")
        try database.run("CREATE INDEX IF NOT EXISTS blobs ON refs (blob)")
        if let stored = try database.run("SELECT value FROM meta WHERE key = 'state'").first?.first?.data {
            state = try Wire.decode(SyncState.self, from: stored)
        } else {
            state = SyncState()
            try change { _ in }
        }
    }

    func close() { database.close() }

    static func remove(at url: URL) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    /// Changes the state and whatever else `body` writes, all or nothing.
    @discardableResult
    func change<T>(_ body: (inout SyncState) throws -> T) throws -> T {
        precondition(!database.inTransaction, "a change inside another would be lost")
        var changed = state
        let result = try database.transaction {
            let result = try body(&changed)
            try database.run("INSERT OR REPLACE INTO meta VALUES ('state', ?)", .blob(Wire.encode(changed)))
            return result
        }
        state = changed
        return result
    }

    func saveKeyring(_ vault: String, _ name: String, _ object: Data) throws {
        try database.run("INSERT OR REPLACE INTO keyrings VALUES (?, ?, ?)", .text(vault), .text(name), .blob(object))
    }

    /// The keyring versions seen in a vault, by name.
    func keyrings(_ vault: String) throws -> [String: Data] {
        try database.run("SELECT name, object FROM keyrings WHERE vault = ?", .text(vault)).reduce(into: [:]) { result, row in
            if let name = row[0].string { result[name] = row[1].data }
        }
    }

    // MARK: Entities

    func entity(_ id: EntityID) throws -> StoredEntity? {
        guard let row = try database.run("SELECT document, published, sent, marks FROM entities WHERE id = ?", .text(id.description)).first,
              let bytes = row[0].data else { return nil }
        return StoredEntity(id: id, document: try Document(bytes), published: row[1].data, sentIn: row[2].int ?? 0,
                            marks: try row[3].data.map { try Wire.decode([StoredEntity.Mark].self, from: $0) } ?? [])
    }

    /// Call inside ``change(_:)``.
    func save(_ entity: StoredEntity) throws {
        precondition(database.inTransaction)
        let id = SQLValue.text(entity.id.description)
        try database.run(
            "INSERT OR REPLACE INTO entities VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)", id, .text(entity.id.kind), .blob(entity.document.save()),
            SQLValue(entity.published), .integer(entity.sentIn), entity.marks.isEmpty ? .null : .blob(try Wire.encode(entity.marks)),
            .integer(entity.isDead ? 1 : 0), .integer(entity.isUnsent ? 1 : 0))
        try setReferences(entity.id, Set(entity.references.map(\.description)))
    }

    /// Erases an entity with a random name, for good.
    func erase(_ id: EntityID) throws {
        precondition(database.inTransaction)
        guard let name = id.randomBytes else { return }
        try setReferences(id, [])
        try database.run("DELETE FROM entities WHERE id = ?", .text(id.description))
        try database.run("INSERT OR IGNORE INTO erased VALUES (?)", .blob(name))
    }

    func isErased(_ id: EntityID) throws -> Bool {
        guard let name = id.randomBytes else { return false }
        return try !database.run("SELECT 1 FROM erased WHERE name = ?", .blob(name)).isEmpty
    }

    func erasedNames() throws -> [Data] { try database.run("SELECT name FROM erased ORDER BY name").compactMap { $0[0].data } }

    /// Erases what another device erased.
    func addErased(_ names: [Data]) throws {
        precondition(database.inTransaction)
        guard !names.isEmpty else { return }
        for name in names { try database.run("INSERT OR IGNORE INTO erased VALUES (?)", .blob(name)) }
        for id in try allIDs() where try isErased(id) { try erase(id) }
    }

    private func setReferences(_ id: EntityID, _ new: Set<String>) throws {
        let entity = SQLValue.text(id.description)
        let old = Set(try database.run("SELECT blob FROM refs WHERE entity = ?", entity).compactMap { $0[0].string })
        for blob in new.subtracting(old) {
            try database.run("INSERT INTO refs VALUES (?, ?)", entity, .text(blob))
            guard try !database.run("SELECT 1 FROM dropped WHERE blob = ?", .text(blob)).isEmpty else { continue }
            try database.run("DELETE FROM dropped WHERE blob = ?", .text(blob))
            try restore(blob)
        }
        for blob in old.subtracting(new) {
            try database.run("DELETE FROM refs WHERE entity = ? AND blob = ?", entity, .text(blob))
            try drop(blob)
        }
    }

    /// Notes a blob nothing refers to. Does nothing while something does.
    func drop(_ blob: String) throws {
        guard try !isReferenced(blob) else { return }
        try database.run("INSERT OR IGNORE INTO dropped VALUES (?, NULL)", .text(blob))
    }

    /// Notes a blob that something refers to again after it was dropped.
    func restore(_ blob: String) throws {
        precondition(database.inTransaction)
        try database.run("INSERT OR REPLACE INTO restored VALUES (?, NULL)", .text(blob))
    }

    private func ids(where condition: String, _ values: [SQLValue] = []) throws -> [EntityID] {
        try database.run("SELECT id FROM entities WHERE \(condition) ORDER BY id", values).compactMap { $0[0].string.flatMap(EntityID.init) }
    }

    func allIDs() throws -> [EntityID] { try ids(where: "1") }
    func livingIDs(kind: String?) throws -> [EntityID] {
        try kind.map { try ids(where: "dead = 0 AND kind = ?", [.text($0)]) } ?? ids(where: "dead = 0")
    }
    func unsentIDs() throws -> [EntityID] { try ids(where: "unsent = 1") }
    func deadIDs() throws -> [EntityID] { try ids(where: "dead = 1") }
    /// Entities with edits that went out after log `number` or not at all.
    func ids(sentAfter number: Int) throws -> [EntityID] { try ids(where: "unsent = 1 OR sent > ?", [.integer(number)]) }
    func isEmpty() throws -> Bool { try database.run("SELECT 1 FROM entities LIMIT 1").isEmpty }

    /// Puts every entity in the next log whole.
    func sendEverythingAgain() throws {
        precondition(database.inTransaction)
        // The marks' own flags are inside a blob, so go through each.
        for id in try allIDs() {
            guard var entity = try entity(id) else { continue }
            entity.published = nil
            for index in entity.marks.indices { entity.marks[index].isSent = false }
            try save(entity)
        }
        for table in ["dropped", "restored"] { try database.run("UPDATE \(table) SET noted = NULL") }
    }

    func removeAllEntities() throws {
        precondition(database.inTransaction)
        for table in ["entities", "erased", "refs", "dropped", "restored", "waiting", "outbox"] { try database.run("DELETE FROM \(table)") }
    }

    // MARK: Waiting for what they build on

    func addWaiting(_ record: WaitingOperation) throws {
        precondition(database.inTransaction)
        try database.run("INSERT INTO waiting (record) VALUES (?)", .blob(Wire.encode(record)))
    }

    func waiting() throws -> [(id: Int, record: WaitingOperation)] {
        try database.run("SELECT id, record FROM waiting ORDER BY id").compactMap { row in
            guard let id = row[0].int, let data = row[1].data else { return nil }
            return (id, try Wire.decode(WaitingOperation.self, from: data))
        }
    }

    func forgetWaiting(_ id: Int) throws { try database.run("DELETE FROM waiting WHERE id = ?", .integer(id)) }

    // MARK: Waiting to erase

    func noted(_ id: EntityID) throws -> [String: Int]? {
        try database.run("SELECT noted FROM entities WHERE id = ?", .text(id.description)).first?[0].data.map { try Wire.decode([String: Int].self, from: $0) }
    }

    /// Writes how far this device has read next to each dead entity, and each
    /// dropped or restored blob, that has nothing noted. Call when nothing is unsent.
    func noteWhatDied(_ applied: [String: Int]) throws {
        precondition(database.inTransaction)
        let noted = SQLValue.blob(try Wire.encode(applied))
        try database.run("UPDATE entities SET noted = ? WHERE dead = 1 AND noted IS NULL", noted)
        for table in ["dropped", "restored"] { try database.run("UPDATE \(table) SET noted = ? WHERE noted IS NULL", noted) }
    }

    func droppedBlobs() throws -> [(blob: String, noted: [String: Int]?)] { try blobs(in: "dropped") }
    func restoredBlobs() throws -> [(blob: String, noted: [String: Int]?)] { try blobs(in: "restored") }

    private func blobs(in table: String) throws -> [(blob: String, noted: [String: Int]?)] {
        try database.run("SELECT blob, noted FROM \(table) ORDER BY blob").compactMap { row in
            guard let blob = row[0].string else { return nil }
            return (blob, try row[1].data.map { try Wire.decode([String: Int].self, from: $0) })
        }
    }

    func forgetDropped(_ blob: String) throws {
        try database.run("DELETE FROM dropped WHERE blob = ?", .text(blob))
        try database.run("DELETE FROM uploads WHERE blob = ?", .text(blob))
    }

    func isRestored(_ blob: String) throws -> Bool { try !database.run("SELECT 1 FROM restored WHERE blob = ?", .text(blob)).isEmpty }
    func forgetRestored(_ blob: String) throws { try database.run("DELETE FROM restored WHERE blob = ?", .text(blob)) }

    // MARK: Blobs

    func isReferenced(_ blob: String) throws -> Bool { try !database.run("SELECT 1 FROM refs WHERE blob = ? LIMIT 1", .text(blob)).isEmpty }
    func referencedBlobs() throws -> [String] { try database.run("SELECT DISTINCT blob FROM refs ORDER BY blob").compactMap { $0[0].string } }

    func addUpload(_ blob: String, next: Int) throws { try database.run("INSERT OR REPLACE INTO uploads VALUES (?, ?)", .text(blob), .integer(next)) }
    func finishUpload(_ blob: String) throws { try database.run("DELETE FROM uploads WHERE blob = ?", .text(blob)) }
    func blobUploads() throws -> [(blob: String, next: Int)] {
        try database.run("SELECT blob, next FROM uploads ORDER BY blob").compactMap { row in row[0].string.map { ($0, row[1].int ?? 0) } }
    }
    func removeAllUploads() throws { try database.run("DELETE FROM uploads") }
    func isUploading(_ blob: String) throws -> Bool { try !database.run("SELECT 1 FROM uploads WHERE blob = ?", .text(blob)).isEmpty }

    // MARK: Outbox

    /// Call inside ``change(_:)``, with whatever the object describes.
    func enqueue(_ name: String, _ body: Data) throws {
        precondition(database.inTransaction)
        try database.run("INSERT OR IGNORE INTO outbox (name, body) VALUES (?, ?)", .text(name), .blob(body))
    }

    func nextOutgoing() throws -> (name: String, body: Data)? {
        guard let row = try database.run("SELECT name, body FROM outbox ORDER BY number LIMIT 1").first, let name = row[0].string,
              let body = row[1].data else { return nil }
        return (name, body)
    }

    func sent(_ name: String) throws { try database.run("DELETE FROM outbox WHERE name = ?", .text(name)) }
    func isOutgoing(prefix: String) throws -> Bool {
        try !database.run("SELECT 1 FROM outbox WHERE substr(name, 1, ?) = ? LIMIT 1", .integer(prefix.count), .text(prefix)).isEmpty
    }
}
