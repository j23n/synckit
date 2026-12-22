import Automerge
import Foundation

/// What the app does with its entities. None of it needs a connection.
extension SyncEngine {
    /// The entities that weren't deleted, in the order of their IDs.
    public func entities(kind: String? = nil) throws -> [EntityID] { try main.livingIDs(kind: kind) }

    /// Reads an entity. `nil` when there is none, or it was deleted.
    ///
    /// Changes made to the document here are lost: use ``edit(_:_:)``.
    public func read<T: Sendable>(_ id: EntityID, _ body: @Sendable (Document) throws -> T) throws -> T? {
        guard let entity = try main.entity(id), !entity.isDead else { return nil }
        return try body(entity.document)
    }

    /// Changes an entity, and creates it when there is none. All of `change`
    /// is saved, or nothing when it throws.
    ///
    /// Throws ``SyncError/deleted(_:)`` for a deleted entity with a random
    /// name. One with a natural key comes back with what it held, so set
    /// everything it should hold.
    @discardableResult
    public func edit<T: Sendable>(_ id: EntityID, _ change: @Sendable (Document) throws -> T) throws -> T {
        try requireEditing()
        return try main.change { state in try edit(id, &state, change) }
    }

    func requireEditing() throws { guard state.catchUp == nil else { throw SyncError.notSetUp } }

    func edit<T>(_ id: EntityID, _ state: inout SyncState, _ change: (Document) throws -> T) throws -> T {
        let entity = try main.entity(id) ?? newEntity(id)
        if try id.isRandom && (entity.isDead || main.isErased(id)) { throw SyncError.deleted(id) }
        entity.document.actor = actor
        let before = entity.heads
        let result = try change(entity.document)
        entity.document.commitWith(message: nil, timestamp: now)
        if entity.heads != before { try main.save(entity) }
        return result
    }

    /// Deletes an entity on every device. One with a random name is erased,
    /// with its blobs, once every device knows. An edit made on another
    /// device that didn't know brings it back.
    ///
    /// The document of one with a natural key stays, without its blobs.
    public func delete(_ id: EntityID) throws {
        try requireEditing()
        guard let existing = try main.entity(id), !existing.isDead else { return }
        try main.change { state in
            if !id.isRandom {
                try edit(id, &state) { document in
                    for key in document.keys(obj: .ROOT) where key.hasPrefix(BlobReference.fieldPrefix) { try document.delete(obj: .ROOT, key: key) }
                }
            }
            guard var entity = try main.entity(id) else { return }
            entity.add([Tombstone(heads: entity.heads.raw(), at: now, device: state.device)], sent: false)
            try main.save(entity)
        }
    }

    func newEntity(_ id: EntityID) throws -> StoredEntity { StoredEntity(id: id, document: try app.genesis(id)?.document() ?? Document()) }

    // MARK: Applying what other devices sent

    /// Adds news about an entity to `replica`. Call inside its
    /// ``Replica/change(_:)``. Throws ``SyncError/incomplete`` when the
    /// changes build on some that aren't there.
    ///
    /// - Parameter isSent: whether the other devices get it without this one.
    func receive(_ name: String, changes: Data? = nil, heads expected: Data? = nil, document: Data? = nil, tombstones: [Tombstone],
                 isSent: Bool = true, into replica: Replica, _ report: inout SyncReport) throws {
        // An ID this version can't read belongs to a newer one.
        guard let id = EntityID(name), try !replica.isErased(id) else { return }
        let known = try replica.entity(id)
        var entity: StoredEntity
        if let known { entity = known } else {
            guard changes != nil || document != nil else { return }
            entity = try newEntity(id)
        }
        let wasSent = known.map { !$0.isUnsent } ?? true, wasDead = entity.isDead, before = known?.heads, marks = entity.marks
        if let changes { try entity.document.applyEncodedChanges(encoded: changes) }
        for head in expected?.heads() ?? [] where entity.document.change(hash: head) == nil { throw SyncError.incomplete }
        if let document { try entity.document.merge(other: Document(document)) }
        entity.add(tombstones, sent: isSent)
        let heads = entity.heads
        guard heads != before || entity.marks != marks else { return }
        // What arrived needn't be sent again, unless it's mixed with edits
        // that haven't gone out.
        if wasSent, isSent { entity.published = heads.raw() }
        try replica.save(entity)
        let isDead = entity.isDead
        if !(isDead && (wasDead || known == nil)) { report.changed.insert(id) }
        if wasDead, !isDead { report.revived.insert(id) }
    }
}
