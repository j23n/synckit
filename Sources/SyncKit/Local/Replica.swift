import Automerge
import Crypto
import Foundation

/// An entity as this device holds it.
struct StoredEntity {
    struct Mark: Codable, Equatable {
        var tombstone: Tombstone
        /// Whether a log carried it, this device's or another's.
        var isSent: Bool
    }

    let id: EntityID
    var document: Document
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
        !marks.isEmpty && heads.isSubset(of: deletedHeads)
    }

    /// The heads that the people who deleted it had seen.
    var deletedHeads: Set<ChangeHash> { marks.reduce(into: []) { $0.formUnion($1.tombstone.heads.heads() ?? []) } }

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

    /// Merges another device's document, or one of this device's from before.
    ///
    /// A stolen device can make two different changes with the same actor and
    /// number, and give one to each of two devices. Automerge can't merge what
    /// they have then. So every device goes on with the same one of the two,
    /// and copies into it, as a change by `device`, what only the other one
    /// has, if the result is smaller than `limit` and within `merged`. All of
    /// it goes out again.
    /// Returns whether Automerge could merge them.
    @discardableResult
    mutating func merge(_ other: Document, by device: String, at now: Date, limit: Int, within merged: HistoryLimit = .merged) -> Bool {
        // After a merge that fails, neither can be used.
        let own = document.fork(), theirs = other.fork()
        do {
            try document.merge(other: other)
            return true
        } catch {}
        let left: Document
        (document, left) = Document.chosen(own, theirs)
        published = nil
        guard !left.heads().isSubset(of: deletedHeads) else { return false }
        let copy = document.fork()
        copy.actor = SyncEngine.newActor(device)
        do {
            try copy.takeOver(left)
            copy.commitWith(message: nil, timestamp: now)
            // The other one wasn't deleted, and may be what the person wants.
            if copy.heads() == heads, isDead { try copy.touch(at: now) }
            try copy.requireSound(since: heads, within: merged)
            if copy.save().count < limit { document = copy }
        } catch {
            // All devices must go on with the same history, also without what
            // can't be copied.
        }
        return false
    }

    mutating func add(_ tombstones: [Tombstone], sent: Bool) {
        for tombstone in tombstones {
            guard let index = marks.firstIndex(where: { $0.tombstone.isSame(as: tombstone) }) else {
                marks.append(Mark(tombstone: tombstone, isSent: sent))
                continue
            }
            switch (marks[index].tombstone.isKept == true, tombstone.isKept == true) {
            case (false, true): marks[index] = Mark(tombstone: tombstone, isSent: sent)
            // Others don't know yet that it was kept.
            case (true, false): break
            default: marks[index].isSent = marks[index].isSent || sent
            }
        }
    }

    /// Whether it came back from a deletion and nobody has said that they want
    /// to keep it.
    var isUnanswered: Bool { !isDead && marks.contains { $0.tombstone.isKept != true } }

    /// Notes that the person wants to keep it, whoever deleted it so far.
    mutating func keep() {
        for index in marks.indices where marks[index].tombstone.isKept != true {
            marks[index].tombstone.isKept = true
            marks[index].isSent = false
        }
    }

    /// Keeps the newest tombstones, but before them those that hold a head of
    /// the document that none newer does.
    mutating func dropSurplusMarks() {
        guard marks.count > Tombstone.most else { return }
        var missing = heads, rest: [Int] = [], kept: [Int] = []
        for index in marks.indices.sorted(by: { (marks[$1].tombstone.at, $1) < (marks[$0].tombstone.at, $0) }) {
            let held = marks[index].tombstone.heads.heads() ?? []
            if missing.isDisjoint(with: held) { rest.append(index) } else { kept.append(index) }
            missing.subtract(held)
        }
        let places = Set((kept + rest).prefix(Tombstone.most))
        marks = marks.indices.filter(places.contains).map { marks[$0] }
    }
}

/// This device's copy of the vault: the entities, the outbox and the state,
/// in one encrypted SQLite file, so each step is saved whole or not at all.
final class Replica: @unchecked Sendable {
    private let database: Database
    let url: URL
    let key: LocalKey
    private(set) var state: SyncState
    /// How big a document may get by an edit made here, in bytes.
    var largestDocument = 100_000_000
    /// How big one may get by merging. Twice that is still under what a reader
    /// accepts in one object.
    var largestMerged: Int { 2 * largestDocument }
    /// What a document may hold after an edit made here, and after merging.
    var edited = HistoryLimit.edited, merged = HistoryLimit.merged

    /// The entities that were saved while a log is put together, or `nil`
    /// while none is.
    var savedMeanwhile: Set<EntityID>?

    /// - Parameter key: gives the key once nobody else can open the file. Its
    ///   parameter says whether the file is new.
    init(url: URL, key: (_ isNew: Bool) throws -> LocalKey) throws {
        self.url = url
        var used: LocalKey?
        database = try Database(url: url) { isNew in
            let key = try key(isNew)
            used = key
            return key.database
        }
        guard let used else { throw SyncError.unreadableCopy }
        self.key = used
        for table in [
            "meta (key TEXT PRIMARY KEY, value BLOB)",
            // `noted`: how far this device had read when it noted that the
            // entity is dead, for erasing it.
            """
            entities (id TEXT PRIMARY KEY, kind TEXT, document BLOB, published BLOB, sent INTEGER, marks BLOB,
                      dead INTEGER, unsent INTEGER, noted BLOB) WITHOUT ROWID
            """,
            // The names of erased entities, hashed. Kept for good, so that an old
            // snapshot or log can't bring one back. `snapshot`: one in the
            // store that lists the name.
            "erased (name BLOB PRIMARY KEY, snapshot TEXT) WITHOUT ROWID",
            // What other devices changed and the app hasn't handled yet.
            "changes (number INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE, revived INTEGER)",
            "refs (entity TEXT, blob TEXT, PRIMARY KEY (entity, blob)) WITHOUT ROWID",
            // Blobs that nothing refers to any more. `noted` as above.
            "dropped (blob TEXT PRIMARY KEY, noted BLOB) WITHOUT ROWID",
            // Dropped blobs that something refers to again. Another device may
            // still delete them from the store. `noted` as above.
            "restored (blob TEXT PRIMARY KEY, noted BLOB) WITHOUT ROWID",
            "outbox (number INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE, body BLOB)",
            // Every valid keyring version seen.
            "keyrings (vault TEXT, name TEXT, object BLOB, PRIMARY KEY (vault, name)) WITHOUT ROWID",
            // Blobs still to go up, their next chunk, and their chunks' hashes
            // if they're known.
            "uploads (blob TEXT PRIMARY KEY, next INTEGER, hashes BLOB)",
            // Blobs of which the store already had some objects when they were
            // to go up, and nobody has looked whether those are whole.
            "unchecked (blob TEXT PRIMARY KEY) WITHOUT ROWID",
            // Entities of which something was left out, because the document
            // would have become too big.
            "overfull (id TEXT PRIMARY KEY) WITHOUT ROWID",
            // Documents that Automerge couldn't merge, by entity and heads,
            // hashed. Each is answered once.
            "clashes (name BLOB PRIMARY KEY) WITHOUT ROWID",
            // What was saved or went since the app's last bookmark.
            "touched (number INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE)",
        ] { try database.run("CREATE TABLE IF NOT EXISTS " + table) }
        try database.run("CREATE INDEX IF NOT EXISTS unsent ON entities (id) WHERE unsent = 1")
        try database.run("CREATE INDEX IF NOT EXISTS dead ON entities (id) WHERE dead = 1")
        try database.run("CREATE INDEX IF NOT EXISTS blobs ON refs (blob)")
        if let stored = try database.run("SELECT value FROM meta WHERE key = 'state'").first?.first?.data {
            do { state = try Wire.decode(SyncState.self, from: stored) } catch let error as DecodingError {
                guard let earlier = EarlierCopy(state: stored) else { throw error }
                guard earlier.vault == nil else { throw SyncError.unreadableCopy }
                state = SyncState()
                let blobs = try database.run("SELECT blob FROM refs UNION SELECT blob FROM dropped").compactMap { $0[0].string }
                try EarlierCopy.renameBlobs(in: url.deletingLastPathComponent().appendingPathComponent("blobs"), blobs)
                try database.run("UPDATE meta SET value = ? WHERE key = 'state'", .blob(Wire.encode(state)))
            }
        } else {
            state = SyncState()
            try database.run("INSERT INTO meta VALUES ('state', ?)", .blob(Wire.encode(state)))
        }
    }

    func close() { database.close() }

    static func remove(at url: URL) {
        for suffix in ["", "-wal", "-shm", "-lock"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    /// Changes the state and whatever else `body` writes, all or nothing.
    @discardableResult
    func change<T>(_ body: (inout SyncState) throws -> T) throws -> T {
        precondition(!database.inTransaction, "a change inside another would be lost")
        var changed = state
        let result = try database.transaction {
            let result = try body(&changed)
            // An edit leaves the state as it was.
            if changed != state { try database.run("INSERT OR REPLACE INTO meta VALUES ('state', ?)", .blob(Wire.encode(changed))) }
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

    func entity(_ id: EntityID) throws -> StoredEntity? { try Self.entity(id, in: database) }

    private static func entity(_ id: EntityID, in database: Database) throws -> StoredEntity? {
        guard let row = try database.run("SELECT document, published, sent, marks FROM entities WHERE id = ?", .text(id.description)).first,
              let bytes = row[0].data else { return nil }
        return StoredEntity(id: id, document: try Document(bytes), published: row[1].data, sentIn: row[2].int ?? 0,
                            marks: try row[3].data.map { try Wire.decode([StoredEntity.Mark].self, from: $0) } ?? [])
    }

    /// Reads entities beside whoever else uses the replica.
    struct Reader {
        fileprivate let database: Database
        func entity(_ id: EntityID) throws -> StoredEntity? { try Replica.entity(id, in: database) }
        func close() { database.close() }
    }

    func reader() throws -> Reader { Reader(database: try Database(reading: url, key: key.database)) }

    /// Call inside ``change(_:)``.
    ///
    /// - Parameter isEdit: whether the person adds to it here. What two
    ///   devices added may be bigger together, and must not stop their logs.
    func save(_ entity: StoredEntity, isEdit: Bool = false) throws {
        precondition(database.inTransaction)
        savedMeanwhile?.insert(entity.id)
        let id = SQLValue.text(entity.id.description), document = entity.document.save()
        guard document.count < (isEdit ? largestDocument : largestMerged) else { throw SyncError.tooLarge(entity.id) }
        try database.run(
            "INSERT OR REPLACE INTO entities VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)", id, .text(entity.id.kind), .blob(document),
            SQLValue(entity.published), .integer(entity.sentIn), entity.marks.isEmpty ? .null : .blob(try Wire.encode(entity.marks)),
            .integer(entity.isDead ? 1 : 0), .integer(entity.isUnsent ? 1 : 0))
        try setReferences(entity.id, Set(entity.references.map(\.description)))
    }

    /// Notes that these went into a log of this device, as they were read. One
    /// that was saved since then still has something to send.
    func noteSent(_ sent: [Packer.Sent], in log: Int) throws {
        precondition(database.inTransaction)
        for item in sent {
            guard savedMeanwhile?.contains(item.id) == false else {
                guard var entity = try entity(item.id) else { continue }
                entity.published = item.heads
                entity.sentIn = log
                for index in entity.marks.indices where item.tombstones.contains(entity.marks[index].tombstone) { entity.marks[index].isSent = true }
                try save(entity)
                continue
            }
            // To save the document again would take many times as long.
            let marks = item.tombstones.map { StoredEntity.Mark(tombstone: $0, isSent: true) }
            try database.run("UPDATE entities SET published = ?, sent = ?, marks = ?, unsent = 0, noted = NULL WHERE id = ?",
                             .blob(item.heads), .integer(log), marks.isEmpty ? .null : .blob(try Wire.encode(marks)), .text(item.id.description))
        }
    }

    /// Erases an entity with a random name, for good.
    func erase(_ id: EntityID) throws {
        precondition(database.inTransaction)
        guard let name = id.erasedName else { return }
        try setReferences(id, [])
        for table in ["entities", "overfull"] { try database.run("DELETE FROM \(table) WHERE id = ?", .text(id.description)) }
        try database.run("INSERT OR IGNORE INTO erased VALUES (?, NULL)", .blob(name))
    }

    /// Removes an entity without a trace, on a device that never was in a
    /// vault.
    func forget(_ id: EntityID) throws {
        precondition(database.inTransaction)
        try setReferences(id, [])
        for table in ["entities", "overfull"] { try database.run("DELETE FROM \(table) WHERE id = ?", .text(id.description)) }
    }

    func noteOverfull(_ id: EntityID) throws {
        precondition(database.inTransaction)
        try database.run("INSERT OR IGNORE INTO overfull VALUES (?)", .text(id.description))
    }

    func isOverfull(_ id: EntityID) throws -> Bool { try !database.run("SELECT 1 FROM overfull WHERE id = ?", .text(id.description)).isEmpty }

    /// Those of them that nobody has deleted.
    func overfull() throws -> [EntityID] { try ids(where: "dead = 0 AND id IN (SELECT id FROM overfull)") }

    /// Notes that a document with these heads doesn't go with the entity's.
    /// Returns whether that's new.
    func noteClash(_ id: EntityID, _ heads: Set<ChangeHash>) throws -> Bool {
        precondition(database.inTransaction)
        let name = Data(SHA256.hash(data: Data(id.description.utf8) + heads.raw()).prefix(16))
        guard try database.run("SELECT 1 FROM clashes WHERE name = ?", .blob(name)).isEmpty else { return false }
        try database.run("INSERT INTO clashes VALUES (?)", .blob(name))
        return true
    }

    func isErased(_ id: EntityID) throws -> Bool {
        guard let name = id.erasedName else { return false }
        return try !database.run("SELECT 1 FROM erased WHERE name = ?", .blob(name)).isEmpty
    }

    func forgetErased() throws { try database.run("DELETE FROM erased") }

    func erasedNames() throws -> [Data] { try database.run("SELECT name FROM erased ORDER BY name").compactMap { $0[0].data } }

    /// Erases what another device erased, as `snapshot` lists it. That one
    /// may not know what this one added to an entity that is too big, so one
    /// that's alive here stays.
    func addErased(_ names: [Data], in snapshot: String?) throws {
        precondition(database.inTransaction)
        let kept = Set(try overfull().compactMap(\.erasedName))
        var isNew = false
        for name in names where name.count == 16 && !kept.contains(name) {
            if try database.run("SELECT 1 FROM erased WHERE name = ?", .blob(name)).isEmpty { isNew = true }
            try database.run("INSERT INTO erased VALUES (?1, ?2) ON CONFLICT (name) DO UPDATE SET snapshot = ifnull(?2, snapshot)",
                             .blob(name), snapshot.map(SQLValue.text) ?? .null)
        }
        guard isNew else { return }
        for id in try allIDs() where try isErased(id) {
            if try entity(id)?.isDead == false { try noteChange(id) }
            try erase(id)
        }
    }

    /// Every erased name is in this device's new snapshot.
    func listErased(in snapshot: String) throws { try database.run("UPDATE erased SET snapshot = ?", .text(snapshot)) }

    /// Whether some erased name is in none of these snapshots.
    func hasUnlistedErased(besides snapshots: [String]) throws -> Bool {
        let marks = snapshots.map { _ in "?" }.joined(separator: ",")
        return try !database.run("SELECT 1 FROM erased WHERE snapshot IS NULL OR snapshot NOT IN (\(marks)) LIMIT 1", snapshots.map(SQLValue.text)).isEmpty
    }

    func isListing(_ snapshot: String) throws -> Bool { try !database.run("SELECT 1 FROM erased WHERE snapshot = ? LIMIT 1", .text(snapshot)).isEmpty }

    // MARK: What the app has to handle

    func noteChange(_ id: EntityID, isRevived: Bool = false) throws {
        precondition(database.inTransaction)
        // Always under a new number, so that handling an earlier change
        // doesn't cover this one.
        let wasRevived = try database.run("SELECT 1 FROM changes WHERE id = ? AND revived = 1", .text(id.description)).isEmpty == false
        try database.run("INSERT OR REPLACE INTO changes (id, revived) VALUES (?, ?)", .text(id.description), .integer(isRevived || wasRevived ? 1 : 0))
    }

    func changes() throws -> [(number: Int, id: EntityID, isRevived: Bool)] {
        try database.run("SELECT number, id, revived FROM changes ORDER BY number").compactMap { row in
            guard let number = row[0].int, let id = row[1].string.flatMap(EntityID.init) else { return nil }
            return (number, id, row[2].int == 1)
        }
    }

    func handledChanges(through number: Int) throws { try database.run("DELETE FROM changes WHERE number <= ?", .integer(number)) }

    // MARK: What changed since the app looked

    /// This copy's name for bookmarks, and how far the app has forgotten what
    /// was touched.
    private struct Touches: Codable {
        var copy: String
        var forgotten = 0
    }

    private func touches() throws -> Touches? {
        try database.run("SELECT value FROM meta WHERE key = 'touches'").first?[0].data.map { try Wire.decode(Touches.self, from: $0) }
    }

    /// Nothing is noted until the first one, so that an app that asks for none
    /// pays nothing.
    func bookmark() throws -> Bookmark {
        try database.transaction {
            guard let touches = try touches() else {
                // The database notes them itself, whatever changes a row.
                for (event, row) in [("INSERT", "new"), ("DELETE", "old")] {
                    try database.run("""
                        CREATE TRIGGER touched_\(event) AFTER \(event) ON entities BEGIN
                          DELETE FROM touched WHERE id = \(row).id;
                          INSERT INTO touched (id) VALUES (\(row).id);
                        END
                        """)
                }
                let new = Touches(copy: UUID().uuidString)
                try database.run("INSERT INTO meta VALUES ('touches', ?)", .blob(Wire.encode(new)))
                return Bookmark(copy: new.copy, number: 0)
            }
            return Bookmark(copy: touches.copy, number: try lastTouch())
        }
    }

    private func lastTouch() throws -> Int { try database.run("SELECT seq FROM sqlite_sequence WHERE name = 'touched'").first?[0].int ?? 0 }

    /// `nil` when nobody knows.
    func touched(since bookmark: Bookmark) throws -> Set<EntityID>? {
        guard let touches = try touches(), touches.copy == bookmark.copy, touches.forgotten <= bookmark.number, try bookmark.number <= lastTouch() else { return nil }
        return Set(try database.run("SELECT id FROM touched WHERE number > ?", .integer(bookmark.number)).compactMap { $0[0].string.flatMap(EntityID.init) })
    }

    func forgetTouched(before bookmark: Bookmark) throws {
        try database.transaction {
            guard var touches = try touches(), touches.copy == bookmark.copy, touches.forgotten < bookmark.number, try bookmark.number <= lastTouch() else { return }
            touches.forgotten = bookmark.number
            try database.run("DELETE FROM touched WHERE number <= ?", .integer(bookmark.number))
            try database.run("UPDATE meta SET value = ? WHERE key = 'touches'", .blob(Wire.encode(touches)))
        }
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
        // Without marks, there's nothing in the document that says so. A library
        // that was never in a vault has it all like this already.
        try database.run("""
            UPDATE entities SET published = NULL, unsent = 1, noted = NULL
            WHERE marks IS NULL AND (published IS NOT NULL OR unsent = 0 OR noted IS NOT NULL)
            """)
        // The marks' own flags are inside a blob, so go through each.
        for id in try ids(where: "marks IS NOT NULL") {
            guard var entity = try entity(id) else { continue }
            entity.published = nil
            for index in entity.marks.indices { entity.marks[index].isSent = false }
            try save(entity)
        }
        for table in ["dropped", "restored"] { try database.run("UPDATE \(table) SET noted = NULL") }
    }

    func removeAllEntities() throws {
        precondition(database.inTransaction)
        for table in ["entities", "refs", "dropped", "restored", "outbox", "overfull", "clashes"] { try database.run("DELETE FROM \(table)") }
    }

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

    /// With those that nothing refers to any more.
    func knownBlobs() throws -> [String] { try referencedBlobs() + droppedBlobs().map(\.blob) }

    /// Puts a blob in line to go up from its first object.
    func addUpload(_ blob: String, hashes: Data? = nil) throws {
        try database.run("INSERT INTO uploads VALUES (?1, -1, ?2) ON CONFLICT (blob) DO UPDATE SET next = -1, hashes = ifnull(?2, hashes)", .text(blob), SQLValue(hashes))
    }
    /// Notes the next chunk to go up; -1 before the first.
    func setUpload(_ blob: String, next: Int, hashes: Data) throws {
        try database.run("UPDATE uploads SET next = ?, hashes = ? WHERE blob = ?", .integer(next), .blob(hashes), .text(blob))
    }
    /// The blobs in line of which nothing has gone up.
    func untouchedUploads() throws -> Set<String> { Set(try database.run("SELECT blob FROM uploads WHERE next = -1").compactMap { $0[0].string }) }
    func finishUpload(_ blob: String) throws { try database.run("DELETE FROM uploads WHERE blob = ?", .text(blob)) }
    /// The blobs still to go up, in the order they were added.
    func blobUploads() throws -> [String] { try database.run("SELECT blob FROM uploads ORDER BY rowid").compactMap { $0[0].string } }
    func upload(_ blob: String) throws -> (next: Int, hashes: Data?)? {
        try database.run("SELECT next, hashes FROM uploads WHERE blob = ?", .text(blob)).first.map { ($0[0].int ?? -1, $0[1].data) }
    }

    /// The last of this device's own logs that carried a change to an entity
    /// that refers to the blob; `nil` when nothing does, or one hasn't gone
    /// out.
    func lastLog(referringTo blob: String) throws -> Int? {
        let row = try database.run("SELECT max(sent), max(unsent) FROM entities JOIN refs ON entity = id WHERE blob = ?", .text(blob)).first
        guard let sent = row?[0].int, row?[1].int == 0 else { return nil }
        return sent
    }
    func setUnchecked(_ blob: String, _ isUnchecked: Bool) throws {
        try database.run(isUnchecked ? "INSERT OR IGNORE INTO unchecked VALUES (?)" : "DELETE FROM unchecked WHERE blob = ?", .text(blob))
    }
    func isUnchecked(_ blob: String) throws -> Bool { try !database.run("SELECT 1 FROM unchecked WHERE blob = ?", .text(blob)).isEmpty }
    func removeAllUploads() throws { try database.run("DELETE FROM uploads") }
    func isUploading(_ blob: String) throws -> Bool { try !database.run("SELECT 1 FROM uploads WHERE blob = ?", .text(blob)).isEmpty }

    // MARK: Outbox

    /// Call inside ``change(_:)``, with whatever the object describes.
    func enqueue(_ name: String, _ body: Data) throws {
        precondition(database.inTransaction)
        try database.run("INSERT OR IGNORE INTO outbox (name, body) VALUES (?, ?)", .text(name), .blob(body))
    }

    /// - Parameter held: what isn't to go out now, by the beginning of its
    ///   name.
    func nextOutgoing(besides held: [String] = []) throws -> (name: String, body: Data)? {
        let condition = held.isEmpty ? "" : "WHERE " + held.map { _ in "name NOT LIKE ? || '%'" }.joined(separator: " AND ")
        guard let row = try database.run("SELECT name, body FROM outbox \(condition) ORDER BY number LIMIT 1", held.map(SQLValue.text)).first, let name = row[0].string,
              let body = row[1].data else { return nil }
        return (name, body)
    }

    func takeBack(prefix: String) throws {
        try database.run("DELETE FROM outbox WHERE substr(name, 1, ?) = ?", .integer(prefix.count), .text(prefix))
    }

    func sent(_ name: String) throws { try database.run("DELETE FROM outbox WHERE name = ?", .text(name)) }
    func isOutgoing(prefix: String) throws -> Bool {
        try !database.run("SELECT 1 FROM outbox WHERE substr(name, 1, ?) = ? LIMIT 1", .integer(prefix.count), .text(prefix)).isEmpty
    }
}
