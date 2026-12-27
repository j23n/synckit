import Automerge
import Foundation

/// Reading everything again under a new device ID (docs/FORMAT.md, "Starting
/// over as a new device").
extension SyncEngine {
    // MARK: Went back?

    /// Whether this device's database went back, for example to a backup: the
    /// store knows of a log of its own that it doesn't, or two of its own
    /// logs share a number. Anyone who can write to the store can put
    /// something under its names, so only what it signed counts.
    private func wentBack(_ session: Session) async throws -> Bool {
        if state.mustStartOver { return true }
        let known = state.applied[device] ?? 0
        let own = try await session.objects.list("log/\(device)/").compactMap(Self.parseLog)
        if state.seen.values.contains(where: { $0.body.applied[device] ?? 0 > known }) { return true }
        if state.snapshots.contains(where: { $0.covers[device] ?? 0 > known }) { return true }
        if hasTwoHistories() { return true }
        // A read marker or log of its own that it doesn't remember writing,
        // if it really is this device's.
        for number in try await session.objects.list("seen/\(device)/").compactMap({ Self.parseMarker($0)?.number }) where number > state.seenNumber {
            if try await isMine("seen/\(device)/\(number)", session) { return true }
        }
        for log in own where log.number > known {
            if try await isMine(log.name, session) { return true }
        }
        for logs in Dictionary(grouping: own, by: \.number).values where logs.count > 1 {
            var signed = 0
            for log in logs where try await isMine(log.name, session) { signed += 1 }
            if signed > 1 { return true }
        }
        return false
    }

    /// Whether another device has read a log under one of this device's
    /// numbers that isn't the one this device or a third one knows.
    private func hasTwoHistories() -> Bool {
        var known: [Int: Data] = [:]
        let claims = state.seen.values.map { ($0.body.applied, $0.body.tags) } + state.snapshots.map { ($0.read, $0.tags) }
        for (read, tags) in claims {
            guard let number = read[device], let tag = tags[device] else { continue }
            if let other = known[number] ?? state.tag(of: device, number), other != tag { return true }
            known[number] = tag
        }
        return false
    }

    /// Whether this device signed an object, readable or not.
    ///
    /// - Parameters:
    ///   - id: the ID it signed as, if that isn't the one it has now.
    ///   - whenHidden: the answer for an object that the store doesn't show.
    private func isMine(_ name: String, as id: String? = nil, whenHidden: Bool = false, _ session: Session) async throws -> Bool {
        do {
            _ = try await openSignature(name, by: id ?? device, session)
            return true
        } catch is SyncError { return false } catch ObjectStoreError.notFound { return whenHidden }
    }

    /// The last of this device's logs that everyone can read: those a
    /// snapshot covers, and the ones after them, up to a number that is
    /// missing or was used twice.
    private func lastReadableLog(_ session: Session) async throws -> LastLog {
        let covering = state.snapshots.max { $0.covers[device] ?? 0 < $1.covers[device] ?? 0 }
        var last = covering?.covers[device] ?? 0, tag = covering?.tags[device]
        let own = Dictionary(grouping: try await session.objects.list("log/\(device)/").compactMap(Self.parseLog), by: \.number)
        while let logs = own[last + 1] {
            var readable = 0, signed = 0
            var random: String?
            for log in logs where try await isMine(log.name, session) {
                signed += 1
                do {
                    _ = try await openEnvelope(log.name, by: device, session)
                    readable += 1
                    random = log.random
                } catch is SyncError {} catch ObjectStoreError.notFound {}
            }
            guard readable == 1, signed == 1 else { break }
            last += 1
            tag = random.flatMap(LogTag.of)
        }
        return LastLog(number: last, tag: tag)
    }

    /// When this device's database went back, replaces its ID in the keyring
    /// with a new one. Goes on where it stopped.
    func startOverIfNeeded(_ report: inout SyncReport) async throws {
        guard state.rebuild == nil, let session else { return }
        if state.replacing == nil {
            guard session.ring.isCurrent(device), try await wentBack(session) else { return }
            let keys = try PrivateKeys.generate(enclave: usesEnclave), id = keys.publicKeys.deviceID
            let hasTwoHistories = hasTwoHistories(), last = try await lastReadableLog(session)
            try secrets.write(Self.keyName(id), keys.serialize())
            try main.change { $0.replacing = .init(id: id, lastLog: last.number, tag: last.tag, hasTwoHistories: hasTwoHistories, since: now) }
        }
        guard var replacing = state.replacing, let stored = try secrets.read(Self.keyName(replacing.id)) else { return }
        if session.ring.isCurrent(device) {
            // The snapshot would give away what this device holds back. And the
            // others wouldn't take a new ID that a void version adds.
            guard !state.isHolding, !isVoided else {
                report.isWaiting = true
                return
            }
            let keys = try PrivateKeys(serialized: stored), objects = session.objects
            if replacing.snapshot == nil {
                // The old ID's logs and snapshots stop counting with the version
                // that replaces it, so a snapshot under the new ID, with all that
                // those have, goes up first.
                let fresh = try freshReplica(replacing.id)
                defer { discard(fresh) }
                var reading = SyncReport(), expected = state.applied, asOther = session
                // Nor may a snapshot of the old ID go that has more of the
                // others' edits than this one.
                expected[device] = replacing.lastLog
                for snapshot in state.snapshots where snapshot.device == device { expected.merge(snapshot.covers) { max($0, $1) } }
                asOther.former = replacing
                asOther.former?.id = device
                try await readLogs(asOther, into: fresh, &reading)
                if !session.reaches(fresh.state.applied, expected) {
                    guard hasWaited(replacing) else {
                        report.isWaiting = true
                        return
                    }
                    // The store has lost some of it. This device sends all it has
                    // again anyway.
                    let read = fresh.state.applied[device] ?? 0
                    if read < replacing.lastLog { (replacing.lastLog, replacing.tag) = (read, fresh.state.tag(of: device, read)) }
                }
                // It names the version before, because the next may never be
                // written, and the others wait for a version that's named.
                replacing.snapshot = try await makeSnapshot(of: fresh, by: replacing.id) { name, body in
                    try await objects.create(name, Self.seal(body, name: name, keys, session.ring))
                }
                try main.change { $0.replacing = replacing }
            }
            // Once the old ID is out, the snapshot is all there is of what it
            // wrote.
            guard let snapshot = replacing.snapshot, try await isStored(snapshot, objects) else {
                report.isWaiting = true
                // The store may have lost it. Then another goes up.
                if let snapshot = replacing.snapshot, now.timeIntervalSince(snapshot.at) > Self.patience,
                   !Set(try await objects.list("snap/\(replacing.id)/")).isSuperset(of: names(of: snapshot)) {
                    replacing.snapshot = nil
                    try main.change { $0.replacing = replacing }
                }
                return
            }
            let new = Keyring.Device(id: replacing.id, keys: keys.publicKeys, addedAt: now)
            // Where devices have read different logs under one number, each of
            // them must send what it read again. So none counts.
            let last = replacing.hasTwoHistories ? LastLog(number: 0) : LastLog(number: replacing.lastLog, tag: replacing.lastLog > 0 ? replacing.tag : nil)
            do { try await writeKeyring(.replace(old: device, lastLog: last, new: new)) } catch SyncError.damaged {
                // A stolen device filled the keyring. The person can still
                // recover the vault.
                report.isWaiting = true
                return
            }
        }
        guard let keyring, keyring.isCurrent(replacing.id), let old = keyring.removed.first(where: { $0.id == device }) else { return }
        try main.change { state in
            state.rebuild = .init(former: .init(id: old.id, lastLog: old.lastLog, hasTwoHistories: replacing.hasTwoHistories))
            // From here on it's about the new ID (``askForMissing``).
            state.mustStartOver = false
            state.formers.append(.init(id: old.id, lastLog: old.lastLog, since: now))
        }
    }

    private func names(of snapshot: SyncState.SnapshotInfo) -> [String] { (0..<snapshot.parts).map { snapshot.part($0 + 1) } + [snapshot.index] }

    func isStored(_ snapshot: SyncState.SnapshotInfo, _ objects: any ObjectStore) async throws -> Bool {
        // A store knows nothing about an object that it doesn't have.
        guard try await Set(objects.list(snapshot.name + "/")).isSuperset(of: names(of: snapshot)) else { return false }
        for name in names(of: snapshot) {
            guard try await objects.isStored(name) else { return false }
        }
        return true
    }

    /// Whether the store has had long enough to show everything.
    private func hasWaited(_ replacing: SyncState.Replacing) -> Bool { now.timeIntervalSince(replacing.since ?? now) > Self.startsOverAfter }

    // MARK: Reading everything again

    static func rebuildFile(_ folder: URL) -> URL { folder.appendingPathComponent("rebuild.sqlite") }

    func freshReplica(_ id: String) throws -> Replica {
        let url = Self.rebuildFile(folder)
        Replica.remove(at: url)
        let fresh = try Replica(url: url) { _ in main.key }
        (fresh.largestDocument, fresh.edited, fresh.merged) = (main.largestDocument, main.edited, main.merged)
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
        guard let stored = try secrets.read(Self.keyName(id)) else { throw SyncError.damaged("device keys") }
        let newKeys = try PrivateKeys(serialized: stored)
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
        let mayGoOn = rebuild.former != nil && state.catchUp == nil && state.replacing.map(hasWaited) == true
        guard mayGoOn || (session.reaches(fresh.state.applied, expected) && !reading.isWaitingForKeyring) else {
            report.isWaiting = true
            return try await askForMissing(expected, applied: fresh.state.applied, id, newKeys, session)
        }
        if rebuild.former != nil {
            // What this device had read before stays, and what the store lacks
            // of it goes out again. So it has read those logs, and says so:
            // new devices may be waiting for them, and nobody else may know.
            let known = session.counted(state.applied, state.lastTags).filter { $0.key != device && $0.value > fresh.state.applied[$0.key] ?? 0 }
            if !known.isEmpty { try fresh.change { for (writer, number) in known { $0.apply(writer, number, state.tag(of: writer, number)) } } }
        }
        try install(fresh, keeping: rebuild.former == nil ? .withAllBlobs : .withNewBlobs, sendingAll: rebuild.former?.hasTwoHistories == true) { state in
            state.device = id
            (state.applied, state.tags) = ([:], [:])
            state.seen = [:]
            state.seenNumber = state.rebuild?.seenNumber ?? 0
            state.lastSeen = nil
            state.snapshots = []
            state.writing = state.replacing?.snapshot
            state.catchUp = nil
            state.replacing = nil
            state.rebuild = nil
        }
        keys = newKeys
    }

    /// After a day of waiting, says in a read marker what the store lacks. The
    /// others may have it.
    private func askForMissing(_ expected: [String: Int], applied: [String: Int], _ id: String, _ newKeys: PrivateKeys, _ session: Session) async throws {
        guard let since = state.rebuild?.since else { return try main.change { $0.rebuild?.since = now } }
        let missing = session.counted(expected).filter { $0.key != id && $0.value > applied[$0.key] ?? 0 }.reduce(into: [:]) { $0[$1.key] = (applied[$1.key] ?? 0) + 1 }
        guard now.timeIntervalSince(since) > Self.patience, !missing.isEmpty else { return }
        // The store may have markers of its own that it doesn't know. Then its
        // database went back while it was reading. The others go by the newest
        // marker, so this one comes after those, and the device starts over
        // once it has read everything.
        var number = state.rebuild?.seenNumber ?? 0, wentBack = false
        for listed in try await session.objects.list("seen/\(id)/").compactMap({ Self.parseMarker($0)?.number }) where listed > number {
            if try await isMine("seen/\(id)/\(listed)", as: id, session) { (number, wentBack) = (max(number, listed), true) }
        }
        guard wentBack || state.rebuild?.missing != missing else { return }
        let marker = try body(SeenBody(applied: [:], missing: missing, keyring: session.ring.id, at: now, formats: [SyncFormat.version]))
        while true {
            try Task.checkCancellation()
            number += 1
            // The number first, so that none is ever used twice.
            try main.change { state in
                state.rebuild?.seenNumber = number
                if wentBack { state.mustStartOver = true }
            }
            let name = "seen/\(id)/\(number)"
            do {
                try await session.objects.create(name, Self.seal(marker, name: name, newKeys, session.ring))
                return try main.change { $0.rebuild?.missing = missing }
            } catch ObjectStoreError.alreadyExists {
                // One of those that the list didn't show, or junk, which
                // readers skip.
                if try await isMine(name, as: id, whenHidden: true, session) { wentBack = true }
            }
        }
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
                    // One under a keyring version that this device doesn't know
                    // any more holds up nothing. It may show later.
                    do { body = try await open(LogBody.self, log.name, by: former.id, session) } catch SyncError.unknownKeyring { continue } catch {
                        guard note(error, log.name, &report) else { throw error }
                        continue
                    }
                    do { try body.check(within: main.merged) } catch {
                        report.rejected.insert(log.name)
                        continue
                    }
                    try main.change { state in
                        guard let index = state.formers.firstIndex(where: { $0.id == former.id }) else { return }
                        var isComplete = true
                        for (place, operation) in body.operations.enumerated() where !state.formers[index].done.contains("\(log.name)#\(place)") {
                            do {
                                try receive(operation.entity, changes: operation.changes, heads: operation.heads,
                                            tombstones: operation.tombstones ?? [], isSent: false, into: main)
                                state.formers[index].done.insert("\(log.name)#\(place)")
                            } catch SyncError.incomplete { isComplete = false }
                        }
                        if isComplete { state.formers[index].done.insert(log.name) }
                    }
                }
            }
        }
    }

    /// What becomes of this device's own entities when the vault's are read
    /// again. Kept whole, because the vault may lack edits that this device
    /// had sent, such as when it lost the logs or their writer lost its place.
    enum Kept {
        case nothing
        /// The vault had them before. Only blobs that it doesn't know go up.
        case withNewBlobs
        /// They come from outside the vault.
        case withAllBlobs
    }

    /// Replaces the entities with those of `fresh`, merged with the kept ones,
    /// in one step.
    ///
    /// - Parameter sendingAll: whether all of it goes out again as this
    ///   device's own.
    func install(_ fresh: Replica, keeping: Kept, sendingAll: Bool = false, _ change: (inout SyncState) throws -> Void) throws {
        /// What the app reads of an entity. Who deleted it is part of that.
        struct Shown: Equatable { var isDead: Bool, heads: Set<ChangeHash>, tombstones: Set<Tombstone> }
        func shown(_ entity: StoredEntity) -> Shown {
            Shown(isDead: entity.isDead, heads: entity.heads, tombstones: Set(entity.marks.map(\.tombstone)))
        }
        var before: [EntityID: Shown] = [:]
        try main.change { state in
            let mine = keeping == .nothing ? [] : try main.allIDs().compactMap { try main.entity($0) }
            let overfull = keeping == .nothing ? [] : try main.overfull(), kept = Set(overfull.compactMap(\.erasedName))
            for id in try main.allIDs() { before[id] = try main.entity(id).map(shown) }
            let dropped = try (main.droppedBlobs() + main.restoredBlobs() + fresh.restoredBlobs()).map(\.blob)
            try change(&state)
            (state.applied, state.tags) = (fresh.state.applied, fresh.state.tags)
            state.begun = fresh.state.begun
            try main.removeAllEntities()
            // The store may have lost the log that deleted one.
            for id in try fresh.allIDs() where try !main.isErased(id) { if let entity = try fresh.entity(id) { try main.save(entity) } }
            for id in try overfull + fresh.overfull() { try main.noteOverfull(id) }
            // Another device may have erased one without knowing all of it.
            try main.addErased(fresh.erasedNames().filter { !kept.contains($0) }, in: nil)
            for dropped in try fresh.droppedBlobs() { try main.drop(dropped.blob) }

            for entity in mine {
                let known = try main.entity(entity.id)
                // Erased meanwhile, or deleted in another vault. The store may
                // have lost a deletion in this one, and others lack it.
                if try known == nil && (main.isErased(entity.id) || (entity.isDead && keeping == .withAllBlobs)) { continue }
                var target = try known ?? newEntity(entity.id)
                target.merge(entity.document, by: state.device, at: now, limit: main.largestMerged, within: main.merged)
                target.add(entity.marks.map(\.tombstone), sent: false)
                target.dropSurplusMarks()
                // Nobody could read a snapshot with one that's too big. The
                // others may have left out what this device added, so it keeps
                // its own.
                let saved = target.document.save()
                if known != nil, saved.count >= main.largestMerged || (try? main.merged.check(saved)) == nil {
                    try main.noteOverfull(entity.id)
                    (target.document, target.published) = (entity.document, nil)
                }
                try main.save(target)
            }
            if sendingAll { try main.sendEverythingAgain() }
            for blob in dropped where try main.isReferenced(blob) { try main.restore(blob) }
            switch keeping {
            case .nothing: try main.removeAllUploads()
            case .withNewBlobs:
                // Nobody else knew of these, and may have taken what went up
                // for leftovers.
                let known = Set(try fresh.referencedBlobs())
                try upload { !known.contains($0.description) }
            case .withAllBlobs: try upload { _ in true }
            }
            for blob in try main.blobUploads() where try !main.isReferenced(blob) { try main.finishUpload(blob) }
            for id in try main.livingIDs(kind: nil) {
                let old = before.removeValue(forKey: id)
                if try main.entity(id).map(shown) != old { try main.noteChange(id, isRevived: old?.isDead == true) }
            }
            for (id, old) in before where !old.isDead { try main.noteChange(id) }
        }
        actor = Self.newActor(device)
        Self.sweepBlobs(folder: folder, main, besides: attaching)
    }
}
