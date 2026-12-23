import Foundation

/// Erasing, collecting blobs, and deleting what nobody needs from the store
/// (docs/FORMAT.md, "Erasing" and "Syncing").
extension SyncEngine {
    func cleanUp(_ report: inout SyncReport) async throws {
        try await readMarkers(&report)
        try await readSnapshotIndexes(&report)
        guard let session, session.ring.isCurrent(device) else { return }
        let ring = session.ring
        report.quietDevices = Set(ring.devices.map(\.id).filter { other in
            // A device that never wrote a marker counts from when it was added.
            other != device && now.timeIntervalSince(state.seen[other]?.body.at ?? ring.devices.first { $0.id == other }?.addedAt ?? now) > Self.quietAfter
        })
        if state.writing != nil { try await finishSnapshot(session, &report) }
        try await checkSnapshot(session, &report)

        // An edit made meanwhile waits for the next sync, and so does this.
        // Part of a snapshot may say that something was deleted before this
        // device has read the log that says so.
        if state.begun.isEmpty, try main.unsentIDs().isEmpty {
            try main.change { state in try main.noteWhatDied(state.applied) }
            if !state.isDisputed { try eraseSettled(session) }
        }
        if !state.isDisputed { try await collectBlobs(session) }
        try await sendMissingBlobs(session)
        try await checkBlobs(session)

        let logs = try await session.objects.list("log/").compactMap(Self.parseLog)
        if !state.isHolding, try main.unsentIDs().isEmpty, try needsSnapshot(logs, session) {
            if try await writeSnapshot() {
                try await upload(&report)
                try await finishSnapshot(session, &report)
            }
        }
        if !state.isDisputed { try await deleteOldObjects(logs, session) }
    }

    /// Reads this device's snapshot back once a week, if it's the newest, and
    /// writes another when it was damaged. The logs it covers are gone.
    private func checkSnapshot(_ session: Session, _ report: inout SyncReport) async throws {
        guard state.writing == nil, let newest = state.newestSnapshot, newest.device == device,
              now.timeIntervalSince(max(state.snapshotCheckedAt ?? .distantPast, newest.at)) > Self.snapshotCheckedEvery else { return }
        do {
            _ = try await open(SnapshotIndex.self, newest.index, by: device, session)
            for number in stride(from: 1, through: newest.parts, by: 1) { _ = try await open(SnapshotPart.self, newest.part(number), by: device, session) }
        } catch is SyncError {
            report.rejected.insert(newest.index)
            try main.change { $0.mustWriteSnapshot = true }
        } catch is ObjectStoreError { return } // Another time.
        try main.change { $0.snapshotCheckedAt = now }
    }

    /// Whether every device knows what this one knew when it had read as far
    /// as `noted`, and this one knows all they did without knowing it.
    func isSettled(_ noted: [String: Int], _ session: Session) -> Bool {
        let lastLogs = session.lastLogs
        guard state.begun.isEmpty else { return false }
        // Nor may a removed device have done something that another one has
        // read and this one hasn't. No marker of its own says so any more.
        for (writer, lastLog) in lastLogs {
            let read = session.ring.devices.compactMap { state.seen[$0.id]?.body.applied[writer] }.max() ?? 0
            guard state.applied[writer] ?? 0 >= min(read, lastLog) else { return false }
        }
        return session.ring.devices.allSatisfy { other in
            guard other.id != device else { return true }
            // A marker written under another keyring version may come from a
            // device that still has edits of a removed one to pass on.
            guard let marker = state.seen[other.id]?.body, marker.keyring == session.ring.id,
                  state.applied[other.id] ?? 0 >= marker.applied[other.id] ?? 0 else { return false }
            // What a device wrote that was never added after all, because its
            // addition lost, doesn't count.
            return noted.allSatisfy { writer, number in
                (!session.ring.isCurrent(writer) && lastLogs[writer] == nil) || marker.applied[writer] ?? 0 >= min(number, lastLogs[writer] ?? number)
            }
        }
    }

    private func eraseSettled(_ session: Session) throws {
        let settled = try main.deadIDs().filter { id in
            // Another device may have added what this one left out, so that
            // it's alive there.
            guard id.isRandom, try !main.isOverfull(id), let noted = try main.noted(id) else { return false }
            return isSettled(noted, session)
        }
        if !settled.isEmpty { try main.change { _ in for id in settled { try main.erase(id) } } }
    }

    private func needsSnapshot(_ logs: [LogName], _ session: Session) throws -> Bool {
        // One with part of another would seem to have all it says.
        guard state.writing == nil, state.begun.isEmpty else { return false }
        guard let newest = state.newestSnapshot else { return try !main.isEmpty() }
        if state.mustWriteSnapshot { return true }
        // What a removed device wrote counts only through a snapshot.
        if session.ring.removed.contains(where: { newest.covers[$0.id] ?? 0 < $0.lastLog && state.applied[$0.id] ?? 0 >= $0.lastLog }) { return true }
        // A device can't get past a log that this one has read. Whoever wrote
        // it answers at once, and the others after a day.
        for (reader, record) in state.seen where session.ring.isCurrent(reader) {
            for (writer, number) in record.body.missing ?? [:] where (session.ring.isCurrent(writer) || number <= session.lastLogs[writer] ?? 0) && state.applied[writer] ?? 0 >= number {
                let mayWait = writer != device && now.timeIntervalSince(record.foundAt) < Self.patience
                // One that was there before didn't help.
                if !mayWait, !state.snapshots.contains(where: { $0.covers[writer] ?? 0 >= number && $0.at > record.foundAt }) { return true }
            }
        }
        let listed = Dictionary(grouping: logs, by: \.device).mapValues { Set($0.map(\.number)) }
        // Logs after the newest snapshot are gone, because one that covered
        // them no longer counts.
        for device in session.ring.devices.map(\.id) {
            let covered = newest.covers[device] ?? 0
            if state.applied[device] ?? 0 > covered, listed[device]?.contains(covered + 1) != true { return true }
        }
        // Any other may just not show yet.
        let hasGap = session.ring.devices.map(\.id).contains { device in
            let numbers = listed[device] ?? []
            return stride(from: (newest.covers[device] ?? 0) + 1, through: state.applied[device] ?? 0, by: 1).contains { !numbers.contains($0) }
        }
        if hasGap, let since = state.gapSince { if now.timeIntervalSince(since) > Self.patience { return true } } else if hasGap != (state.gapSince != nil) {
            try main.change { $0.gapSince = hasGap ? now : nil }
        }
        let uncovered = session.ring.devices.reduce(0) { $0 + max(0, (state.applied[$1.id] ?? 0) - (newest.covers[$1.id] ?? 0)) }
        // A big snapshot is worth more logs.
        if uncovered >= Self.logsBeforeSnapshot * min(max(newest.parts, 1), 16) { return true }
        let age = now.timeIntervalSince(newest.at)
        if uncovered > 0, age > Self.snapshotAge { return true }
        return try age > Self.erasingPause && main.hasUnlistedErased(besides: state.snapshots.map(\.name))
    }

    private func deleteOldObjects(_ logs: [LogName], _ session: Session) async throws {
        let ring = session.ring, others = ring.devices.map(\.id).filter { $0 != device }, removed = session.lastLogs
        // Not this device's own that isn't safe in the store yet.
        guard let newest = state.snapshots.filter({ $0.name != state.writing?.name }).min(by: SyncState.SnapshotInfo.isNewer) else { return }
        let covers = newest.covers
        let isOld = now.timeIntervalSince(state.keyringSince ?? now) > Self.leftoverAge
        let twice = Set(Dictionary(grouping: logs) { "\($0.device)/\($0.number)" }.filter { $1.count > 1 }.keys)
        // Another log under the number of the last one read is there because
        // that device's database went back. It may be the only copy.
        func isKnown(_ log: LogName) -> Bool {
            guard log.number == state.applied[log.device], let tag = state.tag(of: log.device, log.number) else { return true }
            return LogTag.of(log.random) == tag
        }
        for log in logs {
            let isCovered = log.number <= covers[log.device] ?? 0
            if let lastLog = removed[log.device] {
                let mayBeWanted = log.number > lastLog || twice.contains("\(log.device)/\(log.number)")
                if covers[log.device] ?? 0 >= lastLog, isOld || !mayBeWanted { try await session.objects.delete(log.name) }
            } else if isCovered, state.applied[log.device] ?? 0 >= log.number, isKnown(log),
                      others.allSatisfy({ state.seen[$0]?.body.applied[log.device] ?? 0 >= log.number }) {
                try await session.objects.delete(log.name)
            }
        }
        for name in try await session.objects.list("seen/") {
            guard let marker = Self.parseMarker(name) else { continue }
            if removed[marker.device] != nil || (marker.device == device && marker.number < state.seenNumber) { try await session.objects.delete(name) }
        }
        for (key, names) in Self.groupSnapshots(try await session.objects.list("snap/")) {
            let writer = String(key.prefix { $0 != "/" })
            // Those of a removed device, once another holds all that counts
            // of its edits; and parts this device didn't finish.
            let isLeftover = writer == device && !names.contains("index") && state.writing?.name != "snap/\(key)"
            guard isLeftover || removed[writer].map({ covers[writer] ?? 0 >= $0 }) == true else { continue }
            for part in names where part != "index" { try await session.objects.delete("snap/\(key)/\(part)") }
            if names.contains("index") { try await session.objects.delete("snap/\(key)/index") }
        }
    }
}
