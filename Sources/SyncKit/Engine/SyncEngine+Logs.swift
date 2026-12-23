import Automerge
import Foundation

/// Logs, snapshots and read markers (docs/FORMAT.md, "Syncing").
extension SyncEngine {
    // MARK: Names

    /// `seen/<device>/<n>` read back as its parts.
    static func parseMarker(_ name: String) -> (device: String, number: Int)? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "seen", let number = number(parts[2]) else { return nil }
        return (parts[1], number)
    }

    struct LogName {
        var name: String
        var device: String
        var number: Int
        var random: String
    }

    /// `log/<device>/<n>/<random>` read back as its parts.
    static func parseLog(_ name: String) -> LogName? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == "log", let number = number(parts[2]), Keyring.isDeviceID(parts[3]) else { return nil }
        return LogName(name: name, device: parts[1], number: number, random: parts[3])
    }

    /// A number from 1, written the one way the format writes it.
    static func number(_ text: String) -> Int? { Int(text).flatMap { $0 > 0 && String($0) == text ? $0 : nil } }

    // MARK: Logs

    /// Applies other devices' logs in order. When one builds on a log that
    /// is gone, or a snapshot says that there was one, the snapshots have it.
    func readLogs(_ session: Session, into replica: Replica, _ report: inout SyncReport) async throws {
        let ring = session.ring, lastLogs = session.lastLogs.merging(session.former.map { [$0.id: $0.lastLog] } ?? [:]) { first, _ in first }
        if replica.state.applied.keys.allSatisfy({ $0 == replica.state.device }) { try await readSnapshots(session, into: replica, &report) }
        var triedSnapshots = false
        while true {
            let listed = Dictionary(grouping: try await session.objects.list("log/").compactMap(Self.parseLog), by: \.device)
            var isBlocked = false, progressed = true
            while progressed {
                progressed = false
                // A removed device's edits up to its last log are in the
                // snapshot written with its removal.
                isBlocked = ring.removed.contains { $0.id != session.former?.id && replica.state.applied[$0.id] ?? 0 < $0.lastLog }
                for (writer, logs) in listed.sorted(by: { $0.key < $1.key }) where writer != replica.state.device && session.keys(of: writer) != nil {
                    let next = (replica.state.applied[writer] ?? 0) + 1
                    if let former = session.former, writer == former.id, next > former.lastLog { continue }
                    let candidates = logs.filter { $0.number == next }
                    var found: [(log: LogName, body: LogBody)] = [], isUnsure = false
                    for log in candidates {
                        do { found.append((log, try await open(LogBody.self, log.name, by: writer, session))) } catch {
                            guard note(error, log.name, &report) else { throw error }
                            // Junk under the device's name changes nothing, but
                            // this may be its log once the store shows more.
                            switch error {
                            case SyncError.damaged, SyncError.untrusted: break
                            default: isUnsure = true
                            }
                        }
                    }
                    // Without its next log, that device's log stops here,
                    // because later ones build on it.
                    guard !isUnsure, let (log, body) = found.first else {
                        if logs.contains(where: { $0.number >= next }) { isBlocked = true }
                        continue
                    }
                    guard found.count == 1 else {
                        // That device's database went back. It starts over.
                        report.rejected.insert("log/\(writer)/\(next)")
                        isBlocked = true
                        continue
                    }
                    if let previous = body.previous, let known = replica.state.tag(of: writer, next - 1), known != previous,
                       !(triedSnapshots && (session.isLastReader || writer == session.removing)) {
                        // That device's database went back, and this one read
                        // another log under the number before. Its marker says
                        // so until that device has started over. Others may
                        // never see that log, so what it said goes out again.
                        report.rejected.insert(log.name)
                        isBlocked = true
                        if replica === main, !state.sentAgainFor.contains(writer) {
                            try main.change { state in
                                state.sentAgainFor.insert(writer)
                                try main.sendEverythingAgain()
                            }
                        }
                        continue
                    }
                    // Its writer read a log of this device's that this device
                    // doesn't remember. One that's starting over knows.
                    if replica === main, state.replacing == nil, body.after[device] ?? 0 > state.applied[device] ?? 0 { throw SyncError.replaced(log.name) }
                    let isReady = body.after.allSatisfy { other, number in
                        if other == writer || other == replica.state.device { return true }
                        if let lastLog = lastLogs[other] { return (replica.state.applied[other] ?? 0) >= min(number, lastLog) }
                        return !ring.isCurrent(other) || (replica.state.applied[other] ?? 0) >= number
                    }
                    let isLast = triedSnapshots && session.isLastReader
                    guard isReady || isLast else { isBlocked = true; continue }
                    // It may build on a log that doesn't count after all.
                    // Then its writer sends everything again once it knows,
                    // in a snapshot too (``sendSurplus(_:)``), and its log
                    // waits for that.
                    let isSentAgain = body.after.contains { other, number in (!ring.isCurrent(other) || lastLogs[other] != nil) && number > lastLogs[other] ?? 0 }
                    let mayMiss = isLast || ((isSentAgain || state.sentAgainFor.contains(writer)) && triedSnapshots && writer == session.removing)
                    do {
                        try body.check(within: main.merged)
                        try replica.change { state in
                            for operation in body.operations {
                                do {
                                    try receive(operation.entity, changes: operation.changes, heads: operation.heads,
                                                tombstones: operation.tombstones ?? [], into: replica)
                                } catch SyncError.incomplete where mayMiss {}
                            }
                            state.apply(writer, next, LogTag.of(log.random))
                        }
                    } catch let error as DatabaseError { throw error } catch SyncError.incomplete where isSentAgain {
                        isBlocked = true
                        continue
                    } catch {
                        // Signed, but Automerge can't apply it, or it builds
                        // on something that isn't there. A snapshot may help.
                        report.rejected.insert(log.name)
                        isBlocked = true
                        continue
                    }
                    report.appliedLogs += 1
                    progressed = true
                }
            }
            // The store may have lost a device's last log, which leaves no gap.
            let lacks = replica === main && state.snapshots.contains { $0.addsTo(state.applied, except: device) }
            guard isBlocked || lacks, !triedSnapshots else { return }
            triedSnapshots = true
            try await readSnapshots(session, into: replica, &report)
        }
    }

    /// Notes the devices whose logs go on past what could be read.
    func noteWhereStuck(_ session: Session, _ report: inout SyncReport) async throws {
        var stuck: [String: SyncState.StuckRecord] = [:]
        for log in try await session.objects.list("log/").compactMap(Self.parseLog) where log.device != device && session.ring.isCurrent(log.device) {
            let next = (state.applied[log.device] ?? 0) + 1
            guard log.number >= next else { continue }
            stuck[log.device] = state.stuck[log.device].flatMap { $0.number == next ? $0 : nil } ?? .init(number: next, since: now)
        }
        // A new device may need logs that are gone, from a snapshot that is
        // damaged. The same goes for what a removed device wrote, and for any
        // log that the store lost.
        let lastLogs = session.lastLogs
        var wanted = state.snapshots.reduce(into: [:]) { $0.merge($1.covers) { max($0, $1) } }
        wanted = wanted.merging(state.catchUp ?? [:]) { max($0, $1) }.filter { session.ring.isCurrent($0.key) }.merging(lastLogs) { $1 }
        for (writer, number) in wanted where writer != device && stuck[writer] == nil {
            let next = (state.applied[writer] ?? 0) + 1
            if number >= next { stuck[writer] = state.stuck[writer].flatMap { $0.number == next ? $0 : nil } ?? .init(number: next, since: now) }
        }
        report.behind = Set(stuck.keys)
        if stuck != state.stuck { try main.change { $0.stuck = stuck } }
    }

    /// Edits that this device has read but that don't count go out again as
    /// its own: those of a removed device past its last log, and those of a
    /// device whose addition lost to another change. A snapshot goes up too:
    /// other devices can't read past a log of this one that builds on them.
    func sendSurplus(_ session: Session) throws {
        let lastLogs = session.lastLogs, lastTags = session.lastTags
        // Where each of those devices' logs count up to. Before the last one,
        // when this device read another log under that number.
        let surplus = state.applied.reduce(into: [String: Int]()) { result, entry in
            let (writer, number) = entry, last = lastLogs[writer] ?? 0
            guard !session.ring.isCurrent(writer), number >= last else { return }
            var isRight = true
            if last > 0, let right = lastTags[writer] { isRight = state.tag(of: writer, last).map { $0 == right } ?? (number == last) }
            if number > last || !isRight { result[writer] = isRight ? last : last - 1 }
        }
        // So does what came with a part of a snapshot whose rest won't come
        // any more, unless the logs brought it all.
        let begun = state.begun.filter { info in info.read.contains { $0.key != device && $0.value > state.applied[$0.key] ?? 0 } }
        let mayComplete = begun.filter { info in state.snapshots.contains { $0.name == info.name && $0.addsTo(state.applied, except: device) } }
        guard !surplus.isEmpty || begun.count != mayComplete.count else {
            if state.begun != begun { try main.change { $0.begun = begun } }
            return
        }
        try main.change { state in
            state.begun = mayComplete
            for (writer, last) in surplus { state.goBack(writer, to: last) }
            state.mustWriteSnapshot = true
            try main.sendEverythingAgain()
        }
    }

    /// Puts what hasn't gone out in this device's next logs, in parts of
    /// about 1 MB that others take (``LogBody/check(within:)``).
    func writeLogs() async throws {
        var remaining = try main.unsentIDs()[...]
        while !remaining.isEmpty {
            try main.change { state in
                let number = (state.applied[state.device] ?? 0) + 1
                var operations: [Operation] = [], size = 0, room = main.merged
                while let id = remaining.first {
                    guard var entity = try main.entity(id) else { remaining.removeFirst(); continue }
                    let heads = entity.heads
                    let changes = heads == entity.publishedHeads ? nil : try entity.document.encodeChangesSince(heads: entity.publishedHeads)
                    let fits = changes.map { (try? room.take($0)) != nil } ?? true
                    if size > 0, !fits || size + (changes?.count ?? 0) > Self.logBytes { break }
                    // The others refuse this log. A document takes less.
                    if !fits { state.mustWriteSnapshot = true }
                    let tombstones = entity.marks.filter { !$0.isSent }.map(\.tombstone)
                    operations.append(Operation(entity: id.description, changes: changes, heads: changes == nil ? nil : heads.raw(), tombstones: tombstones.isEmpty ? nil : tombstones))
                    size += (changes?.count ?? 0) + tombstones.reduce(200) { $0 + $1.heads.count }
                    entity.published = heads.raw()
                    entity.sentIn = number
                    for index in entity.marks.indices { entity.marks[index].isSent = true }
                    try main.save(entity)
                    remaining.removeFirst()
                }
                guard !operations.isEmpty else { return }
                let after = state.applied.filter { $0.key != state.device }
                // The random part is chosen now and kept in the outbox, so
                // sending it again uses the same name.
                let random = UUID().uuidString.lowercased()
                let log = LogBody(after: after, previous: state.tag(of: state.device, number - 1), operations: operations)
                try main.enqueue("log/\(state.device)/\(number)/\(random)", body(log))
                state.apply(state.device, number, LogTag.of(random))
            }
            // Edits and reads needn't wait for all of them.
            await Task.yield()
        }
    }

    // MARK: Read markers

    /// Writes a read marker when there's something new, and once a week.
    ///
    /// Whoever reads that this device has read a log takes it that all it had
    /// edited before has arrived. So while it holds edits back, or hasn't read
    /// what the vault has, it says nothing new about that, nor that it follows
    /// a new version: whoever does has passed on what a removed device wrote.
    func writeMarker() throws {
        guard let keyring else { return }
        let isBehind = try state.catchUp != nil || (state.isHolding && !main.unsentIDs().isEmpty)
        let applied = isBehind ? state.lastSeen?.applied ?? [:] : state.applied, tags = isBehind ? state.lastSeen?.tags ?? [:] : state.lastTags
        let followed = isBehind ? state.lastSeen?.keyring ?? keyring.id : keyring.id
        let late = state.stuck.filter { now.timeIntervalSince($0.value.since) > Self.patience }.mapValues(\.number), missing = late.isEmpty ? nil : late
        let lacking = state.lacking.filter { now.timeIntervalSince($0.value) > Self.patience }.keys.sorted(), most = SeenBody.mostMissingBlobs
        // Others each time, because nobody may have the first ones any more.
        let start = lacking.count > most ? state.seenNumber * most % lacking.count : 0
        let missingBlobs = lacking.isEmpty ? nil : Array((lacking[start...] + lacking[..<start]).prefix(most)).sorted()
        let isDue = now.timeIntervalSince(state.lastSeen?.at ?? now) > Self.markerAge || (lacking.count > most && now.timeIntervalSince(state.lastSeen?.at ?? now) > Self.patience)
        let isSameBlobs = lacking.count > most ? state.lastSeen?.missingBlobs != nil : state.lastSeen?.missingBlobs == missingBlobs
        // A new device says only what it lacks.
        if state.catchUp != nil, missing == nil { return }
        guard isDue || state.lastSeen?.applied != applied || state.lastSeen?.tags != tags || state.lastSeen?.keyring != followed || state.lastSeen?.missing != missing
            || !isSameBlobs else { return }
        try main.change { state in
            let marker = SeenBody(applied: applied, tags: tags, missing: missing, missingBlobs: missingBlobs, keyring: followed, at: now, formats: [SyncFormat.version])
            state.seenNumber += 1
            state.lastSeen = marker
            try main.enqueue("seen/\(state.device)/\(state.seenNumber)", body(marker))
        }
    }

    func readMarkers(_ report: inout SyncReport) async throws {
        guard let session else { return }
        let new = try await markers(session, after: state.seen.mapValues(\.number), &report)
        if !new.isEmpty { try main.change { $0.seen.merge(new) { $1 } } }
    }

    /// The newest read marker of each other device that counts and that opens,
    /// where it's newer than the one numbered in `known`.
    func markers(_ session: Session, after known: [String: Int], _ report: inout SyncReport) async throws -> [String: SyncState.SeenRecord] {
        let listed = Dictionary(grouping: try await session.objects.list("seen/").compactMap(Self.parseMarker), by: \.device)
        var result: [String: SyncState.SeenRecord] = [:]
        for (writer, markers) in listed where writer != device && session.ring.isCurrent(writer) {
            for number in markers.map(\.number).sorted(by: >) where result[writer] == nil && number > known[writer] ?? 0 {
                let name = "seen/\(writer)/\(number)"
                do { result[writer] = .init(number: number, body: try await open(SeenBody.self, name, by: writer, session), foundAt: now) } catch {
                    guard note(error, name, &report) else { throw error }
                }
            }
        }
        return result
    }

    // MARK: Snapshots

    /// The names in `snap/`, by snapshot: the device and random part, then
    /// what comes after them.
    static func groupSnapshots(_ names: [String]) -> [String: Set<String>] {
        var groups: [String: Set<String>] = [:]
        for name in names {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4, parts[0] == "snap", Keyring.isDeviceID(parts[1]), Keyring.isDeviceID(parts[2]) else { continue }
            groups["\(parts[1])/\(parts[2])", default: []].insert(parts[3])
        }
        return groups
    }

    /// The complete snapshots of devices that count, the newest first, and the
    /// erased names that those not in `known` list, by snapshot.
    func indexes(_ session: Session, known: [SyncState.SnapshotInfo],
                 _ report: inout SyncReport) async throws -> (snapshots: [SyncState.SnapshotInfo], erased: [String: [Data]]) {
        var result: [SyncState.SnapshotInfo] = [], erased: [String: [Data]] = [:]
        for (key, names) in Self.groupSnapshots(try await session.objects.list("snap/")).sorted(by: { $0.key < $1.key }) where names.contains("index") {
            let parts = key.split(separator: "/").map(String.init), writer = parts[0]
            guard session.keys(of: writer) != nil else { continue }
            var info: SyncState.SnapshotInfo
            if let old = known.first(where: { $0.device == writer && $0.random == parts[1] }) { info = old } else {
                info = .init(device: writer, random: parts[1], read: [:], tags: [:], covers: [:], parts: 0, at: now)
                do {
                    let index = try await open(SnapshotIndex.self, info.index, by: writer, session)
                    (info.read, info.tags) = (index.covers, index.tags)
                    info.parts = index.parts
                    erased[info.name] = stride(from: 0, to: index.erased.count, by: 16).map { Data(index.erased.dropFirst($0).prefix(16)) }
                } catch {
                    guard note(error, info.index, &report) else { throw error }
                    continue
                }
            }
            // Parts go up before the index and are deleted before it. One
            // that misses a part is on its way out.
            guard info.parts == 0 || (1...info.parts).allSatisfy({ names.contains(String($0)) }) else { continue }
            if let former = session.former, writer == former.id, !former.hasTwoHistories, info.read[writer] ?? 0 > former.lastLog { continue }
            info.covers = session.counted(info.read, info.tags)
            result.append(info)
        }
        result.sort(by: SyncState.SnapshotInfo.isNewer)
        return (result, erased)
    }

    func readSnapshotIndexes(_ report: inout SyncReport) async throws {
        guard let session else { return }
        let found = try await indexes(session, known: state.snapshots, &report)
        guard found.snapshots != state.snapshots else { return }
        try main.change { state in
            state.snapshots = found.snapshots
            // The newest last, because it stays the longest.
            for info in found.snapshots.reversed() { if let names = found.erased[info.name] { try main.addErased(names, in: info.name) } }
        }
    }

    /// Applies the snapshots that hold anything `replica` hasn't read, the
    /// newest first.
    ///
    /// - Parameter own: whether also those that only have more of what this
    ///   device wrote, before its database went back.
    func readSnapshots(_ session: Session, into replica: Replica, own: Bool = false, _ report: inout SyncReport) async throws {
        // What was erased comes first, because older ones may still hold it.
        let found = try await indexes(session, known: replica === main ? state.snapshots : [], &report)
        try replica.change { _ in for info in found.snapshots.reversed() { try replica.addErased(found.erased[info.name] ?? [], in: info.name) } }
        next: for info in found.snapshots where info.addsTo(replica.state.applied, except: own ? "" : replica.state.device) {
            let dropped: [String]
            do { dropped = try await open(SnapshotIndex.self, info.index, by: info.device, session).dropped } catch {
                guard note(error, info.index, &report) else { throw error }
                continue next
            }
            for number in stride(from: 1, through: info.parts, by: 1) {
                let part: SnapshotPart
                do { part = try await open(SnapshotPart.self, info.part(number), by: info.device, session) } catch {
                    guard note(error, info.part(number), &report) else { throw error }
                    continue next
                }
                do {
                    try part.check(within: main.merged)
                    try replica.change { state in
                        if number < info.parts, !state.begun.contains(where: { $0.name == info.name }) { state.begun.append(info) }
                        for entity in part.entities {
                            try receive(entity.entity, document: entity.document, tombstones: entity.tombstones ?? [], into: replica)
                        }
                    }
                } catch let error as DatabaseError { throw error } catch {
                    // Automerge can't merge it. Leave the whole snapshot.
                    report.rejected.insert(info.part(number))
                    continue next
                }
            }
            // What a stolen device says about devices that never were would stay
            // in everything this one writes.
            let everyDevice = state.everyDevice.union(session.ring.devices.map(\.id)).union(session.lastLogs.keys)
            try replica.change { state in
                state.begun.removeAll { $0.name == info.name }
                for (writer, number) in info.read where everyDevice.contains(writer) && writer != state.device && number > state.applied[writer] ?? 0 { state.apply(writer, number, info.tags[writer]) }
                for blob in dropped where BlobReference(blob) != nil { try replica.drop(blob) }
            }
        }
    }

    /// Puts every entity in a new snapshot, in the outbox. Everything must
    /// have gone into a log; an edit made meanwhile puts it off. Returns
    /// whether there is one.
    @discardableResult
    func writeSnapshot() async throws -> Bool {
        let info = try await makeSnapshot(of: main, by: device) { name, body in
            try main.change { _ in try main.enqueue(name, body) }
            await Task.yield()
        }
        guard let info else {
            try main.change { _ in try main.takeBack(prefix: "snap/") }
            return false
        }
        try main.change { state in
            state.writing = info
            try main.listErased(in: info.name)
        }
        return true
    }

    /// Passes the objects of a snapshot of `replica` to `put`, the index
    /// last. `nil` when it has an edit that hasn't gone into a log.
    func makeSnapshot(of replica: Replica, by device: String, put: (String, Data) async throws -> Void) async throws -> SyncState.SnapshotInfo? {
        var info = SyncState.SnapshotInfo(device: device, random: UUID().uuidString.lowercased(), read: replica.state.applied,
                                          tags: replica.state.lastTags, covers: replica.state.applied, parts: 0, at: now)
        var entities: [SnapshotEntity] = [], size = 0, room = main.merged
        for id in try replica.allIDs() {
            guard let entity = try replica.entity(id) else { continue }
            if replica === main, entity.isUnsent { return nil }
            let document = entity.document.save()
            let fits = (try? room.take(document)) != nil
            if size > 0, !fits || size + document.count > Self.partBytes {
                info.parts += 1
                try await put(info.part(info.parts), body(SnapshotPart(entities: entities)))
                (entities, size, room) = ([], 0, main.merged)
                try? room.take(document)
            }
            let tombstones = entity.marks.map(\.tombstone)
            entities.append(SnapshotEntity(entity: id.description, document: document, tombstones: tombstones.isEmpty ? nil : tombstones))
            size += document.count + tombstones.reduce(200) { $0 + $1.heads.count }
        }
        if !entities.isEmpty {
            info.parts += 1
            try await put(info.part(info.parts), body(SnapshotPart(entities: entities)))
        }
        let dropped = try replica.droppedBlobs().map(\.blob)
        let erased = try replica.erasedNames().reduce(into: Data()) { $0 += $1 }
        try await put(info.index, body(SnapshotIndex(covers: info.read, tags: info.tags, at: now, parts: info.parts, dropped: dropped, erased: erased)))
        return info
    }

    /// Reads this device's new snapshot back, and only then deletes the ones
    /// it covers.
    func finishSnapshot(_ session: Session, _ report: inout SyncReport) async throws {
        guard var written = state.writing else { return }
        // A device may have been removed since it was written.
        written.covers = session.counted(written.read, written.tags)
        do {
            let index = try await open(SnapshotIndex.self, written.index, by: device, session)
            guard index.covers == written.read, index.parts == written.parts else { throw SyncError.damaged(written.index) }
            for number in stride(from: 1, through: written.parts, by: 1) { _ = try await open(SnapshotPart.self, written.part(number), by: device, session) }
            // Only the copy on this device was read, if it isn't up yet.
            guard try await isStored(written, session.objects) else { return }
        } catch {
            var isMissing = false
            if case ObjectStoreError.notFound = error { isMissing = true }
            // The store may not show it yet, unless another device has
            // deleted it because its own covers it.
            let isCovered = state.snapshots.contains { $0.name != written.name && !written.addsTo($0.covers, except: "") }
            if isMissing, !isCovered, now.timeIntervalSince(written.at) < Self.erasingPause { return }
            guard isMissing || error is SyncError else { throw error }
            // Or what arrived isn't what was sent. Another one goes up when
            // it's due.
            if !isMissing { report.rejected.insert(written.index) }
            try await delete(written, session)
            try main.change { state in
                // Nor may it still go up when it was held back.
                try main.takeBack(prefix: written.name + "/")
                state.writing = nil
                if isCovered { state.mustWriteSnapshot = false }
            }
            return
        }
        try main.change { state in
            state.snapshots = (state.snapshots.filter { $0.name != written.name } + [written]).sorted(by: SyncState.SnapshotInfo.isNewer)
            state.writing = nil
            state.mustWriteSnapshot = false
        }
        guard !state.isDisputed else { return }
        // Of two that cover the same, only one device deletes the other's.
        for old in state.snapshots where SyncState.SnapshotInfo.isNewer(written, old) && !old.addsTo(written.covers, except: "") {
            // It lists an erased name that the new one doesn't.
            if try main.isListing(old.name) { continue }
            try await delete(old, session)
            try main.change { $0.snapshots.removeAll { $0.name == old.name } }
        }
    }

    private func delete(_ snapshot: SyncState.SnapshotInfo, _ session: Session) async throws {
        for number in stride(from: 1, through: snapshot.parts, by: 1) { try await session.objects.delete(snapshot.part(number)) }
        try await session.objects.delete(snapshot.index)
    }
}
