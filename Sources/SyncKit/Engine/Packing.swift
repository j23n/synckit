import Foundation

/// Puts entities into the logs and snapshots that go to the store.
///
/// A whole library takes a minute or more. So this runs beside the engine, with
/// a connection of its own, and edits and reads don't wait for it.
struct Packer: Sendable {
    let reader: Replica.Reader
    /// What others take in one object.
    let limit: HistoryLimit

    init(_ replica: Replica, limit: HistoryLimit) throws { (reader, self.limit) = (try replica.reader(), limit) }

    func close() { reader.close() }

    /// What went into a log of one entity.
    struct Sent: Sendable {
        var id: EntityID
        /// The document's heads, as they were read.
        var heads: Data
        var tombstones: [Tombstone]
    }

    struct Log: Sendable {
        var operations: [Operation] = []
        var sent: [Sent] = []
        /// What it had no room for.
        var rest: ArraySlice<EntityID>
        /// Whether the others refuse it, because one entity alone is too much.
        var isTooMuch = false
    }

    /// Takes the first of `ids`, as many as go into a log of about 1 MB.
    @concurrent
    func log(of ids: ArraySlice<EntityID>) async throws -> Log {
        var result = Log(rest: ids), size = 0, room = limit
        while let id = result.rest.first {
            guard let entity = try reader.entity(id) else { result.rest.removeFirst(); continue }
            let heads = entity.heads
            let changes = heads == entity.publishedHeads ? nil : try entity.document.encodeChangesSince(heads: entity.publishedHeads)
            let fits = changes.map { (try? room.take($0)) != nil } ?? true
            if size > 0, !fits || size + (changes?.count ?? 0) > SyncEngine.logBytes { break }
            if !fits { result.isTooMuch = true }
            let tombstones = entity.marks.filter { !$0.isSent }.map(\.tombstone), raw = heads.raw()
            result.operations.append(Operation(entity: id.description, changes: changes, heads: changes == nil ? nil : raw, tombstones: tombstones.isEmpty ? nil : tombstones))
            result.sent.append(Sent(id: id, heads: raw, tombstones: entity.marks.map(\.tombstone)))
            size += (changes?.count ?? 0) + tombstones.reduce(200) { $0 + $1.heads.count }
            result.rest.removeFirst()
        }
        return result
    }

    struct Part: Sendable {
        /// Compressed and encoded, for the outbox. `nil` when there was nothing
        /// left to put in it.
        var body: Data?
        var rest: ArraySlice<EntityID>
        /// Whether it stopped at an edit that hasn't gone into a log.
        var isUnsent = false
    }

    /// Takes the first of `ids`, as many as go into a part of a snapshot.
    @concurrent
    func part(of ids: ArraySlice<EntityID>, refusingUnsent: Bool) async throws -> Part {
        var result = Part(rest: ids), entities: [SnapshotEntity] = [], size = 0, room = limit
        while let id = result.rest.first {
            guard let entity = try reader.entity(id) else { result.rest.removeFirst(); continue }
            if refusingUnsent, entity.isUnsent {
                result.isUnsent = true
                return result
            }
            let document = entity.document.save(), fits = (try? room.take(document)) != nil
            if size > 0, !fits || size + document.count > SyncEngine.partBytes { break }
            let tombstones = entity.marks.map(\.tombstone)
            entities.append(SnapshotEntity(entity: id.description, document: document, tombstones: tombstones.isEmpty ? nil : tombstones))
            size += document.count + tombstones.reduce(200) { $0 + $1.heads.count }
            result.rest.removeFirst()
        }
        if !entities.isEmpty { result.body = try Wire.compress(Wire.encode(SnapshotPart(entities: entities))) }
        return result
    }
}
