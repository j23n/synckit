import Automerge
import Foundation

/// Reading everything again under a new device ID (docs/FORMAT.md, "Starting
/// over as a new device").
extension SyncEngine {
    // MARK: Went back?

    /// Whether this device's database went back, for example to a backup: the
    /// store knows of a log of its own that it doesn't, or two of its own
    /// logs share a number.
    private func wentBack(_ session: Session) async throws -> Bool {
        if state.mustStartOver { return true }
        let known = state.applied[device] ?? 0
        let own = try await session.objects.list("log/\(device)/").compactMap(Self.parseLog)
        if Dictionary(grouping: own, by: \.number).values.contains(where: { $0.count > 1 }) { return true }
        if state.seen.values.contains(where: { $0.body.applied[device] ?? 0 > known }) { return true }
        if state.snapshots.contains(where: { $0.covers[device] ?? 0 > known }) { return true }
        // A read marker or log of its own that it doesn't remember writing,
        // if it really is this device's.
        for number in try await session.objects.list("seen/\(device)/").compactMap({ Self.parseMarker($0)?.number }) where number > state.seenNumber {
            if try await isMine("seen/\(device)/\(number)", session) { return true }
        }
        for log in own where log.number > known {
            if try await isMine(log.name, session) { return true }
        }
        return false
    }

    private func isMine(_ name: String, _ session: Session) async throws -> Bool {
        do {
            _ = try await openEnvelope(name, by: device, session)
            return true
        } catch SyncError.unknownKeyring { return true } catch is SyncError { return false } catch ObjectStoreError.notFound { return false }
    }

    /// The last of this device's logs that everyone can read: those a
    /// snapshot covers, and the ones after them, up to a number that is
    /// missing or was used twice.
    private func lastReadableLog(_ session: Session) async throws -> Int {
        var last = state.snapshots.compactMap { $0.covers[device] }.max() ?? 0
        let own = Dictionary(grouping: try await session.objects.list("log/\(device)/").compactMap(Self.parseLog), by: \.number)
        while let logs = own[last + 1], logs.count == 1, try await isMine(logs[0].name, session) { last += 1 }
        return last
    }

    /// When this device's database went back, replaces its ID in the keyring
    /// with a new one. Goes on where it stopped.
    func startOverIfNeeded() async throws {
        guard state.rebuild == nil, let session else { return }
        if state.replacing == nil {
            guard session.ring.isCurrent(device), try await wentBack(session) else { return }
            let id = UUID().uuidString.lowercased()
            let lastLog = try await lastReadableLog(session)
            try secrets.write(Self.keyName(id), PrivateKeys.generate(enclave: usesEnclave).serialize())
            try main.change { $0.replacing = .init(id: id, lastLog: lastLog) }
        }
        guard let replacing = state.replacing, let stored = try secrets.read(Self.keyName(replacing.id)) else { return }
        if session.ring.isCurrent(device) {
            let new = Keyring.Device(id: replacing.id, keys: try PrivateKeys(serialized: stored).publicKeys, addedAt: now)
            try await writeKeyring(.replace(old: device, lastLog: replacing.lastLog, new: new))
        }
        guard let keyring, keyring.isCurrent(replacing.id), let old = keyring.removed.first(where: { $0.id == device }) else { return }
        try main.change { state in
            state.rebuild = .init(former: .init(id: old.id, lastLog: old.lastLog))
            state.formers.append(.init(id: old.id, lastLog: old.lastLog, since: now))
        }
    }

    // MARK: Reading everything again

    func freshReplica(_ id: String) throws -> Replica {
        let url = folder.appendingPathComponent("rebuild.sqlite")
        Replica.remove(at: url)
        let fresh = try Replica(url: url)
        try fresh.change { $0.device = id }
        return fresh
    }

    func discard(_ fresh: Replica) {
        fresh.close()
        Replica.remove(at: fresh.url)
    }

    /// Reads the vault into a new replica under this device's new ID, then
    /// puts it in place of the old one in one step, with the edits that hadn't
    /// gone out. A stop before that starts it from the beginning.
    func rebuild(_ report: inout SyncReport) async throws {
        guard let rebuild = state.rebuild, let id = state.replacing?.id, let session, session.ring.isCurrent(id) else { return }
        let fresh = try freshReplica(id)
        defer { discard(fresh) }
        var reading = SyncReport()
        try await readLogs(session, into: fresh, &reading)
        report.rejected.formUnion(reading.rejected)
        report.appliedLogs += reading.appliedLogs
        // The store may not show everything yet. Wait until it shows what
        // this device or the one that added it had read.
        var expected = state.catchUp ?? [:]
        if rebuild.former != nil { expected.merge(state.applied) { max($0, $1) } }
        guard session.reaches(fresh.state.applied, expected), !reading.isWaitingForKeyring else {
            report.isWaitingForKeyring = true
            return
        }

        guard let stored = try secrets.read(Self.keyName(id)) else { throw SyncError.damaged("device keys") }
        let newKeys = try PrivateKeys(serialized: stored)
        try install(fresh, keeping: rebuild.former.map { .unsent(after: fresh.state.applied[$0.id] ?? 0) } ?? .everything, &report) { state in
            state.device = id
            state.applied = [:]
            state.seen = [:]
            state.seenNumber = 0
            state.lastSeen = nil
            state.snapshots = []
            state.writing = nil
            state.catchUp = nil
            state.replacing = nil
            state.mustStartOver = false
            state.rebuild = nil
            state.erased = false
        }
        keys = newKeys
    }

    /// Reads the logs this device wrote under earlier IDs that don't count,
    /// for edits it no longer has, and sends those as its own. Again on each
    /// sync, because the store may show them late.
    func readLostLogs(_ session: Session, _ report: inout SyncReport) async throws {
        for former in state.formers {
            guard now.timeIntervalSince(former.since) < 2 * Self.leftoverAge else {
                try main.change { state in state.formers.removeAll { $0.id == former.id } }
                continue
            }
            var session = session
            session.former = .init(id: former.id, lastLog: former.lastLog)
            let logs = Dictionary(grouping: try await session.objects.list("log/\(former.id)/").compactMap(Self.parseLog), by: \.number)
            for (number, same) in logs.sorted(by: { $0.key < $1.key }) where number > former.lastLog || same.count > 1 {
                for log in same.sorted(by: { $0.name < $1.name }) where !former.done.contains(log.name) {
                    let body: LogBody
                    do { body = try await open(LogBody.self, log.name, by: former.id, session) } catch {
                        guard note(error, log.name, &report) else { throw error }
                        continue
                    }
                    try main.change { state in
                        guard let index = state.formers.firstIndex(where: { $0.id == former.id }) else { return }
                        var isComplete = true
                        for (place, operation) in body.operations.enumerated() where !state.formers[index].done.contains("\(log.name)#\(place)") {
                            do {
                                try receive(operation.entity, changes: operation.changes, heads: operation.heads,
                                            tombstones: operation.tombstones ?? [], isSent: false, into: main, &report)
                                state.formers[index].done.insert("\(log.name)#\(place)")
                            } catch SyncError.incomplete { isComplete = false }
                        }
                        if isComplete { state.formers[index].done.insert(log.name) }
                    }
                }
            }
        }
    }

    /// Which of this device's own entities go into what was read again.
    enum Kept {
        case nothing
        /// Those with edits that aren't in its logs up to a number.
        case unsent(after: Int)
        case everything
    }

    /// Replaces the entities with those of `fresh`, merged with the kept ones,
    /// in one step.
    func install(_ fresh: Replica, keeping: Kept, _ report: inout SyncReport,
                 _ change: (inout SyncState) throws -> Void) throws {
        var before: [EntityID: Set<String>] = [:]
        try main.change { state in
            let kept: [EntityID] = switch keeping {
            case .nothing: []
            case .unsent(let number): try main.ids(sentAfter: number)
            case .everything: try main.allIDs()
            }
            let mine = try kept.compactMap { try main.entity($0) }
            for id in try main.livingIDs(kind: nil) { before[id] = try main.entity(id).map { Set($0.heads.map(\.debugDescription)) } }
            let dropped = try (main.droppedBlobs() + main.restoredBlobs() + fresh.restoredBlobs()).map(\.blob)
            try change(&state)
            state.applied = fresh.state.applied
            try main.removeAllEntities()
            for id in try fresh.allIDs() { if let entity = try fresh.entity(id) { try main.save(entity) } }
            try main.addErased(fresh.erasedNames())
            for dropped in try fresh.droppedBlobs() { try main.drop(dropped.blob) }
            for waiting in try fresh.waiting() { try main.addWaiting(waiting.record) }

            for entity in mine {
                let known = try main.entity(entity.id)
                // Erased meanwhile, or never sent: gone either way.
                if try known == nil && (entity.isDead || main.isErased(entity.id)) { continue }
                var target = try known ?? newEntity(entity.id)
                try target.document.merge(other: entity.document)
                target.add(entity.marks.map(\.tombstone), sent: false)
                try main.save(target)
            }
            for blob in dropped where try main.isReferenced(blob) { try main.restore(blob) }
            if case .everything = keeping { try uploadEveryBlob() }
        }
        actor = ActorId()
        for id in try main.livingIDs(kind: nil) {
            let heads = try main.entity(id).map { Set($0.heads.map(\.debugDescription)) }
            if before.removeValue(forKey: id) != heads { report.changed.insert(id) }
        }
        report.changed.formUnion(before.keys)
        if case .nothing = keeping { try main.change { _ in try main.removeAllUploads() } }
        try Self.sweepBlobs(folder: folder, main)
    }
}
