import Automerge
import Foundation

/// A moment in the history of a device's copy (``SyncEngine/bookmark()``).
public struct Bookmark: Codable, Hashable, Sendable {
    /// Another one after the copy was made anew.
    let copy: String
    let number: Int
}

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

    /// Reads many entities, several at the same time, such as when an app works
    /// out everything it shows. Pass them in the order of ``entities(kind:)``,
    /// which is the fastest.
    ///
    /// The results are in the order of `ids`: `nil` when there is none, or it
    /// was deleted. Edits go on meanwhile. An entity that is edited may be read
    /// before or after that, so read it again.
    public nonisolated func readAll<T: Sendable>(_ ids: [EntityID], _ body: @escaping @Sendable (EntityID, Document) throws -> T) async throws -> [T?] {
        guard !ids.isEmpty else { return [] }
        let parts = Parts(count: ids.count), main = main
        let readers = min(ProcessInfo.processInfo.activeProcessorCount, (ids.count + Parts.size - 1) / Parts.size)
        return try await withThrowingTaskGroup(of: [(start: Int, values: [T?])].self) { group in
            for _ in 0..<max(1, readers) {
                group.addTask {
                    let reader = try main.reader()
                    defer { reader.close() }
                    var result: [(start: Int, values: [T?])] = []
                    while let part = parts.next() {
                        try Task.checkCancellation()
                        result.append((part.lowerBound, try ids[part].map { id in
                            guard let entity = try reader.entity(id), !entity.isDead else { return nil }
                            return try body(id, entity.document)
                        }))
                    }
                    return result
                }
            }
            var all: [(start: Int, values: [T?])] = []
            for try await some in group { all += some }
            return all.sorted { $0.start < $1.start }.flatMap(\.values)
        }
    }

    /// Where this device's copy is now, for an app that keeps what it worked
    /// out from the entities. Take it before you read them.
    public func bookmark() throws -> Bookmark { try main.bookmark() }

    /// The entities that were saved or went since a bookmark, by whomever. Some
    /// may be as they were. `nil` when nobody knows, such as after the app
    /// forgot them or this device got a new copy: then read everything.
    public func touched(since bookmark: Bookmark) throws -> Set<EntityID>? { try main.touched(since: bookmark) }

    /// Forgets what ``touched(since:)`` says up to a bookmark, and which
    /// entities went before it. Call it once the app has written down what it
    /// worked out, with that bookmark.
    public func forgetTouched(before bookmark: Bookmark) throws { try main.forgetTouched(before: bookmark) }

    /// Changes an entity, and creates it when there is none. All of `change`
    /// is saved, or nothing when it throws. A new entity that `change` leaves
    /// empty isn't created.
    ///
    /// Throws ``SyncError/deleted(_:)`` for a deleted entity with a random
    /// name. One with a natural key comes back with what it held, also when
    /// `change` changes nothing, so set everything it should hold.
    @discardableResult
    public func edit<T: Sendable>(_ id: EntityID, _ change: @Sendable (Document) throws -> T) throws -> T {
        try requireEditing()
        return try main.change { state in try edit(id, &state, change) }
    }

    /// Changes several entities and deletes others: all of it, or nothing when
    /// something throws.
    public func edit(_ changes: [(id: EntityID, change: @Sendable (Document) throws -> Void)], deleting deleted: [EntityID] = []) throws {
        try requireEditing()
        try main.change { state in
            for (id, change) in changes { try edit(id, &state, change) }
            for id in deleted { try delete(id, &state) }
        }
    }

    /// Whether something edited here hasn't gone up.
    public func hasUnsentEdits() throws -> Bool { try !main.unsentIDs().isEmpty || main.isOutgoing(prefix: "log/") }

    /// What other devices changed that the app hasn't handled yet, such as
    /// after it was stopped. Works without a connection.
    public func unhandledChanges() throws -> SyncReport {
        var report = SyncReport()
        try fill(&report)
        return report
    }

    /// Call once the app has worked its files or tables out again from what a
    /// report says changed.
    public func handled(_ report: SyncReport) throws {
        try main.change { state in
            try main.handledChanges(through: report.lastChange)
            if report.recoveryCodeChanged { state.isCodeChanged = false }
            if !report.revived.isEmpty { state.returned = (state.returned ?? []).union(report.revived) }
        }
    }

    /// The entities that came back after they were gone from this device, from
    /// every report that was handled. Each stays here until it's kept
    /// (``keep(_:)``) or deleted again on any device, so that the person can be
    /// asked about it at any time.
    public func returned() throws -> Set<EntityID> {
        guard let returned = state.returned else { return [] }
        return try returned.filter { try main.entity($0)?.isUnanswered == true }
    }

    /// The person wants to keep an entity that came back (``returned()``). The
    /// other devices don't ask about it any more once they've synced. When
    /// someone deletes it after that and it comes back again, they do.
    public func keep(_ id: EntityID) throws {
        try main.change { state in
            if var entity = try main.entity(id), entity.isUnanswered {
                entity.keep()
                try main.save(entity)
            }
            state.returned?.remove(id)
            if state.returned?.isEmpty == true { state.returned = nil }
        }
    }

    func fill(_ report: inout SyncReport) throws {
        let changes = try main.changes()
        report.changed = Set(changes.map(\.id))
        // Not one that the person already kept on another device.
        report.revived = Set(try changes.filter { try $0.isRevived && main.entity($0.id).map { $0.isDead || $0.isUnanswered } != false }.map(\.id))
        report.lastChange = changes.last?.number ?? 0
        report.tooLarge = Set(try main.overfull())
        report.recoveryCodeChanged = state.isCodeChanged
    }

    /// Without a vault, nobody else has to know what is gone. It goes when the
    /// app starts again, so that an undo before that still finds it.
    static func freeWhatIsGone(_ main: Replica, in folder: URL) throws {
        guard main.state.vault == nil else { return }
        let dead = try main.deadIDs().filter(\.isRandom)
        if !dead.isEmpty { try main.change { _ in for id in dead { try main.erase(id) } } }
        let dropped = try main.droppedBlobs().map(\.blob)
        let restored = try main.restoredBlobs().map(\.blob)
        guard !dropped.isEmpty || !restored.isEmpty else { return }
        try main.change { _ in
            for blob in dropped { try main.forgetDropped(blob) }
            for blob in restored { try main.forgetRestored(blob) }
        }
    }

    func requireEditing() throws { guard state.catchUp == nil else { throw SyncError.notReady } }

    func edit<T>(_ id: EntityID, _ state: inout SyncState, isDeletion: Bool = false, _ change: (Document) throws -> T) throws -> T {
        let entity = try main.entity(id) ?? newEntity(id)
        if try id.isRandom && (entity.isDead || main.isErased(id)) { throw SyncError.deleted(id) }
        entity.document.actor = actor
        let before = entity.heads
        let result = try change(entity.document)
        entity.document.commitWith(message: nil, timestamp: now)
        if entity.isDead, entity.heads == before {
            // It comes back with just what it held. Only a change says so.
            try entity.document.touch(at: now)
        }
        if entity.heads != before {
            // The others would refuse it.
            do { try entity.document.requireSound(since: before, within: isDeletion ? main.merged : main.edited) } catch Wire.CompressionError.tooLarge { throw SyncError.tooLarge(id) } catch { throw SyncError.unsound(id) }
            try main.save(entity, isEdit: !isDeletion)
        }
        return result
    }

    /// Deletes an entity on every device. One with a random name is erased,
    /// with its blobs, once every device knows, or without a vault when the
    /// app starts again. An edit made on another
    /// device that didn't know brings it back.
    ///
    /// The document of one with a natural key stays, without its blobs,
    /// unless it's too big for even that change.
    public func delete(_ id: EntityID) throws {
        try requireEditing()
        try main.change { state in try delete(id, &state) }
    }

    private func delete(_ id: EntityID, _ state: inout SyncState) throws {
        guard let existing = try main.entity(id), !existing.isDead else { return }
        if !id.isRandom {
            do {
                try edit(id, &state, isDeletion: true) { document in
                    for key in document.keys(obj: .ROOT) where key.hasPrefix(BlobReference.fieldPrefix) { try document.delete(obj: .ROOT, key: key) }
                }
            } catch SyncError.tooLarge {}
        }
        guard var entity = try main.entity(id) else { return }
        // Together they name all heads. To join those with a change could make
        // the document too big.
        let heads = entity.heads.raw(), size = Tombstone.mostHeads * 32
        entity.add(stride(from: 0, to: heads.count, by: size).map { Tombstone(heads: Data(heads.dropFirst($0).prefix(size)), at: now, device: state.device) }, sent: false)
        entity.dropSurplusMarks()
        try main.save(entity)
    }

    /// Who deleted an entity that is there all the same, and who edited it, to
    /// ask the person whether to keep it. `nil` when nobody deleted it, it's
    /// gone, or the person kept it (``keep(_:)``).
    ///
    /// One with a natural key may also have been made again on purpose, which
    /// looks the same.
    public func revival(of id: EntityID) throws -> Revival? {
        guard let entity = try main.entity(id), entity.isUnanswered,
              let deletion = entity.marks.map(\.tombstone).filter({ $0.isKept != true }).max(by: { ($0.at, $0.device) < ($1.at, $1.device) }) else { return nil }
        let edits = entity.heads.subtracting(entity.deletedHeads).compactMap { hash in
            entity.document.change(hash: hash).flatMap { change in Self.writer(of: change.actorId).map { (device: $0, at: change.timestamp) } }
        }
        guard let edit = edits.max(by: { ($0.at, $0.device) < ($1.at, $1.device) }) else { return nil }
        return Revival(deletedOn: deletion.device, deletedAt: deletion.at, editedOn: edit.device, editedAt: edit.at)
    }

    func newEntity(_ id: EntityID) throws -> StoredEntity { StoredEntity(id: id, document: try app.genesis(id)?.document() ?? Document()) }

    // MARK: Applying what other devices sent

    /// Adds news about an entity to `replica`. Call inside its
    /// ``Replica/change(_:)``, after a ``HistoryLimit`` has let the changes or
    /// the document through. Throws ``SyncError/incomplete`` when the changes
    /// build on some that aren't there.
    ///
    /// What would make the document too big is left out, and the entity noted
    /// as ``Replica/overfull()``. Otherwise nothing else in that log, or after
    /// it, would ever arrive.
    ///
    /// - Parameter isSent: whether the other devices get it without this one.
    func receive(_ name: String, changes: Data? = nil, heads: Data? = nil, document: Data? = nil, tombstones: [Tombstone],
                 isSent: Bool = true, into replica: Replica) throws {
        // An ID that this version can't read may belong to a newer one. To
        // skip it would lose it: a snapshot would cover the log without it.
        guard let id = EntityID(name) else { throw SyncError.damaged(name) }
        guard try !replica.isErased(id) else { return }
        do { try merge(id, changes: changes, heads: heads, document: document, tombstones: tombstones, isSent: isSent, into: replica) } catch {
            switch error {
            case SyncError.tooLarge, Wire.CompressionError.tooLarge: try replica.noteOverfull(id)
            // It builds on something that was left out.
            case SyncError.incomplete where try replica.isOverfull(id): break
            default: throw error
            }
            try merge(id, tombstones: tombstones, isSent: isSent, into: replica)
        }
    }

    private func merge(_ id: EntityID, changes: Data? = nil, heads expected: Data? = nil, document: Data? = nil, tombstones: [Tombstone],
                       isSent: Bool, into replica: Replica) throws {
        let known = try replica.entity(id)
        var entity: StoredEntity
        if let known { entity = known } else {
            guard changes != nil || document != nil else { return }
            entity = try newEntity(id)
        }
        let wasSent = known.map { !$0.isUnsent } ?? true, wasDead = entity.isDead, before = known?.heads, marks = entity.marks
        entity.add(tombstones, sent: isSent)
        func apply(_ changes: Data, to document: Document) throws {
            let known = document.heads()
            try document.applyEncodedChanges(encoded: changes)
            // Throws where asking for a single change would stop the app.
            _ = try document.encodeChangesSince(heads: known)
            for head in expected?.heads() ?? [] where document.change(hash: head) == nil { throw SyncError.incomplete }
        }
        let start = entity.heads, own = entity.document.fork()
        var other = try document.map { try Document($0) }, wasMerged = true, isNewClash = false
        if let changes {
            do { try apply(changes, to: entity.document) } catch SyncError.incomplete { throw SyncError.incomplete } catch {
                // They may be a whole history that this one doesn't go with.
                (entity.document, other) = (own, Document())
                if let other { try apply(changes, to: other) }
            }
        }
        if let other {
            try other.requireSound(since: [], within: replica.merged)
            let theirs = other.heads(), unmerged = (document: entity.document.fork(), published: entity.published)
            wasMerged = entity.merge(other, by: replica.state.device, at: now, limit: replica.largestMerged, within: replica.merged)
            if !wasMerged {
                // The same one may come again, such as in a snapshot that can
                // never be read to the end. It has nothing more to give.
                isNewClash = try replica.noteClash(id, theirs)
                if !isNewClash { (entity.document, entity.published) = unmerged }
            }
        }
        entity.dropSurplusMarks()
        let heads = entity.heads, isChanged = heads != before || entity.marks != marks
        // After a merge that failed, all of the document goes out again, also
        // when nothing in it is new here: the other device needs it.
        guard isChanged || isNewClash else { return }
        if heads != before { try entity.document.requireSound(since: wasMerged ? start : [], within: replica.merged) }
        // What arrived needn't be sent again, unless it's mixed with edits
        // that haven't gone out.
        if wasSent, isSent, wasMerged { entity.published = heads.raw() }
        try replica.save(entity)
        let isDead = entity.isDead
        if isChanged, !(isDead && (wasDead || known == nil)) { try replica.noteChange(id, isRevived: wasDead && !isDead) }
    }
}

/// Hands out the parts of a list to whoever is free.
private final class Parts: @unchecked Sendable {
    static let size = 64
    private let lock = NSLock()
    private let count: Int
    private var start = 0

    init(count: Int) { self.count = count }

    func next() -> Range<Int>? {
        lock.withLock {
            guard start < count else { return nil }
            defer { start += Self.size }
            return start..<min(start + Self.size, count)
        }
    }
}
