import Crypto
import Foundation

/// Following and changing the keyring (docs/FORMAT.md, "The keyring").
extension SyncEngine {
    static func keyName(_ device: String) -> String { "device-keys/\(device)" }

    /// Opens a version as this device, or as the ID it's about to take.
    /// Throws `removed` when the version removes this device, and returns
    /// `nil` when it doesn't know it.
    static func open(_ checked: Keyring.Checked, for state: SyncState, _ secrets: any SecretStore) throws -> Keyring? {
        var isRemoved = false
        // A version from before it replaced its ID may know only the old one.
        let former: [String] = state.pending.compactMap { if case let .replace(old, _, _) = $0.change { old } else { nil } }
        for id in [state.replacing?.id, state.device].compactMap({ $0 }) + former.reversed() {
            guard let stored = try secrets.read(keyName(id)) else { continue }
            do { return try Keyring.open(checked, reader: id, keys: PrivateKeys(serialized: stored)) } catch SyncError.removed { isRemoved = true } catch SyncError.notSetUp {}
        }
        if isRemoved { throw SyncError.removed }
        return nil
    }

    /// The vault keys of every version this device can open, for reading.
    static func readKeys(_ replica: Replica, _ secrets: any SecretStore) throws -> [Data: SymmetricKey] {
        guard let vault = replica.state.vault else { return [:] }
        return try replica.keyrings(vault).values.reduce(into: [:]) { result, object in
            guard let checked = try? Keyring.decode(object) else { return }
            if let opened = try? open(checked, for: replica.state, secrets) { result.merge(opened.sealer.keys) { first, _ in first } }
            for id in replica.state.oldIDs {
                guard let stored = try secrets.read(keyName(id)) else { continue }
                if let opened = try? Keyring.open(checked, reader: id, keys: PrivateKeys(serialized: stored)) { result.merge(opened.sealer.keys) { first, _ in first } }
            }
        }
    }

    /// Puts this device's acknowledgment of the version it follows in the
    /// outbox, once.
    func acknowledge() throws {
        guard let keyring, state.acks[device]?.contains(keyring.id.hex) != true else { return }
        try main.change { state in
            try main.enqueue("ack/\(state.device)/\(keyring.id.hex)", body(AckBody(version: keyring.version, id: keyring.id)))
            state.acks[state.device, default: []].insert(keyring.id.hex)
        }
    }

    /// Every valid version in `store` that descends from `first`, after it.
    /// Parents come before their children.
    func versions(from first: Keyring.Checked, in store: VaultStore) async throws -> [Keyring.Checked] {
        // A version is never deleted, so one seen before is there, whatever
        // the store shows now.
        let known = store.vault == state.vault ? try main.keyrings(store.vault) : [:]
        let listed = Set(try await store.list(Keyring.prefix)).union(known.keys)
            .compactMap { name in Keyring.parse(name).map { (name: name, parsed: $0) } }
        let byVersion = Dictionary(grouping: listed) { $0.parsed.version }
        var valid: [Data: Keyring.Checked] = [first.id: first]
        var result = [first]
        var number = first.version + 1
        while let names = byVersion[number] {
            for (name, parsed) in names.sorted(by: { $0.name < $1.name }) {
                let checked: Keyring.Checked
                let key = store.vault + "/" + name
                if let cached = keyringCache[key] { checked = cached } else {
                    let object: Data
                    if let saved = known[name] { object = saved } else {
                        do { object = try await store.get(name) } catch ObjectStoreError.notFound { continue }
                    }
                    guard let decoded = try? Keyring.decode(object), decoded.id.hex == parsed.id else { continue }
                    checked = decoded
                }
                guard let parent = valid[checked.payload.parent] else { continue }
                let isValid = known[name] != nil || Keyring.isValidChild(checked, of: parent)
                // One whose signatures don't hold may be replaced by one
                // whose do.
                if isValid || Keyring.isSigned(checked, onTopOf: parent) { keyringCache[key] = checked }
                guard isValid else { continue }
                valid[checked.id] = checked
                result.append(checked)
            }
            number += 1
        }
        return result
    }

    /// The acknowledgments in the store that aren't in `known` yet, by device.
    /// Each counts only when signed by a device that the version it names
    /// lists. `ring` opens them.
    func readAcks(_ versions: [Keyring.Checked], _ store: VaultStore, _ ring: Keyring, known: [String: Set<String>],
                  _ report: inout SyncReport) async throws -> [String: Set<String>] {
        let byID = Dictionary(versions.map { ($0.id.hex, $0) }) { first, _ in first }
        var result: [String: Set<String>] = [:]
        for name in try await store.list("ack/") {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, let node = byID[parts[2]], known[parts[1]]?.contains(parts[2]) != true,
                  let signer = node.payload.devices.first(where: { $0.id == parts[1] }) else { continue }
            let object: Data
            do { object = try await store.get(name) } catch ObjectStoreError.notFound { continue } catch ObjectStoreError.unavailable {
                report.unavailable.insert(name)
                continue
            }
            let plain: Data
            // One that can't be opened yet waits: it may be sealed under a
            // key this device doesn't have yet.
            do { plain = try ring.sealer.open(SignedObject.open(object, name: name, vault: store.vault, signer: signer.keys), name: name) } catch SyncError.unknownKeyring { continue } catch {
                report.rejected.insert(name)
                continue
            }
            guard let envelope = try? Wire.decode(Envelope.self, from: plain),
                  let ack = try? Wire.decode(AckBody.self, from: Wire.decompress(envelope.body, limit: 1_000_000)),
                  ack.id == node.id, ack.version == node.version else {
                report.rejected.insert(name)
                continue
            }
            result[signer.id, default: []].insert(node.id.hex)
        }
        return result
    }

    /// Follows the version all devices follow, and makes changes that lost
    /// again.
    func readKeyring(_ report: inout SyncReport) async throws {
        guard let current = keyring, let first = try state.first.map(Keyring.decode), let vault = state.vault else { throw SyncError.notSetUp }
        justWritten = []
        let objects = VaultStore(base: store, vault: vault)
        let versions = try await versions(from: first, in: objects)
        try await putBack(versions, in: objects)
        let readable = current.adding(readKeys: try main.change { state in try remember(versions, &state) })
        keyring = readable
        let acks = try await readAcks(versions, objects, readable, known: state.acks, &report)
        if !acks.isEmpty { try main.change { $0.acks.merge(acks) { $0.union($1) } } }

        let tree = KeyringTree(versions, acks: state.acks)
        guard case .follow(let choice)? = tree.outcome(following: current.id) else {
            // Blobs go up in calls of their own, and mustn't for anyone whom
            // one of those versions removed.
            let known = tree.lineage(of: current.id), listed = Set(current.devices.map(\.id))
            var questions: [String: Set<String>] = [:]
            for version in versions where !known.contains(version.id) {
                for id in version.payload.removed.map(\.id) where listed.contains(id) && id != device && state.answered[id]?.contains(version.id.hex) != true {
                    questions[id, default: []].insert(version.id.hex)
                }
            }
            let isLeaked = tree.isKeyLeaked(of: current.checked)
            if state.questions != questions || state.mustChangeKey != isLeaked { try main.change { ($0.questions, $0.mustChangeKey) = (questions, isLeaked) } }
            throw SyncError.keyringStalemate
        }
        // Before anything can fail, for the same reason.
        var questions = questions(choice, state)
        if choice.version.id != current.id {
            questions.merge(state.questions) { $0.union($1) }
            if choice.version.payload.format > SyncFormat.version {
                for id in Set(current.devices.map(\.id)).subtracting(choice.version.payload.devices.map(\.id)) where id != device {
                    questions[id, default: []].insert(choice.version.id.hex)
                }
            }
        }
        let isLeaked = tree.isKeyLeaked(of: choice.version)
        if state.questions != questions || state.mustChangeKey != isLeaked { try main.change { ($0.questions, $0.mustChangeKey) = (questions, isLeaked) } }
        // Whoever may stay, as far as the person knows, may have the keys too.
        // But not those that another side may still use: that side would see
        // it and change its key, and so on without end.
        let staying = Set(state.answered.keys).subtracting(state.heldFor).union(state.oldIDs + [device])
        func withheld(_ ring: Keyring, _ choice: KeyringTree.Choice) -> [Data: Set<String>] {
            choice.withheld(for: state.device).filter { !ring.shared.contains($0.key) }.reduce(into: [:]) {
                $0[$1.key] = choice.openKeys.contains($1.key) ? $1.value : $1.value.subtracting(staying)
            }
        }
        let knownKeys = Set(versions.map(\.payload.keyID))
        keyring?.withheld = withheld(readable, choice)
        keyring?.knownKeys = knownKeys
        let last = choice.version
        // Whatever this device signs is void for the others, so to make its
        // changes again would never end. The recovery code settles it.
        // So is a new ID, because the old one signs for it.
        let replaced = state.pending.compactMap { if case .replace(let old, _, _) = $0.change { old } else { nil } }
        isVoided = !choice.voided.isDisjoint(with: replaced + [device])
        // Devices that removed each other are listed here, and one of them
        // removed this one too. Nobody passes the key of that side on to it,
        // so what's written there can't be read before the code settles it.
        let isShutOut = choice.openKeys.contains { readable.sealer.keys[$0] == nil && keyring?.withheld[$0]?.contains(device) == true }
        let isDisputed = choice.isDisputed || isVoided || isShutOut
        report.isKeyringDisputed = isDisputed
        (rivals, contested, formerIDs) = (choice.rivals, choice.contested, choice.formerIDs)
        if state.isDisputed != isDisputed { try main.change { $0.isDisputed = isDisputed } }
        if last.payload.format > SyncFormat.version { throw SyncError.needsNewerApp }
        if last.id != current.id {
            try takeUpNewID(last, tree, choice)
            let opened: Keyring?
            do { opened = try Self.open(last, for: state, secrets) } catch SyncError.removed {
                try main.change { $0.removed = true }
                throw SyncError.removed
            }
            guard let opened else {
                // It doesn't list this device. The one that added it writes
                // its change again, and until then this device waits.
                if !state.isLeftOut { try main.change { $0.isLeftOut = true } }
                report.isLeftOut = true
                return
            }
            try main.change { state in
                state.keyring = last.object
                state.keyringSince = now
                if last.payload.recovery != current.payload.recovery {
                    state.isCodeChanged = true
                    state.recoverySavedAt = tree.recoverySince(last.id)
                }
                // From now on, blobs would go up for them too.
                state.questions = self.questions(choice, state)
                // The others may have taken its blobs for leftovers.
                if state.isLeftOut { try upload { $0.writer == device } }
                state.isLeftOut = false
            }
            keyring = opened.adding(readKeys: readable.sealer.keys)
            keyring?.withheld = withheld(opened, choice)
            keyring?.knownKeys = knownKeys
        }
        let pending = state.pending
        if state.catchUp == nil, state.rebuild == nil, !isVoided { try await removeAgain(choice) }
        try await settle(pending, tree, choice)
        // One that's void would change nothing. Until another device has
        // changed the key, or the code settles it, this one sends no edits.
        if state.catchUp == nil, state.rebuild == nil, !isVoided { try await changeKey() }
        if keyring?.id == last.id, state.catchUp == nil, state.rebuild == nil, !isVoided { try await passOn(tree, choice) }
        // What this device wrote may have changed who is in the vault, and so
        // who mustn't read what it sends next.
        if let written = keyring, written.id != last.id,
           case .follow(let next)? = KeyringTree(versions + justWritten, acks: state.acks).outcome(following: written.id), next.version.id == written.id {
            keyring?.withheld = withheld(written, next)
            (contested, formerIDs) = (next.contested, next.formerIDs)
            return try hold(next, &report)
        }
        try hold(choice, &report)
    }

    /// Notes the ID under which `last` lists this device, when its folder went
    /// back to before it took that one. It then goes on as after a stop in the
    /// middle of starting over. Without this, it would take its own change for
    /// a removal by another device.
    private func takeUpNewID(_ last: Keyring.Checked, _ tree: KeyringTree, _ choice: KeyringTree.Choice) throws {
        let listed = Set(last.payload.devices.map(\.id))
        guard !listed.contains(device), state.replacing.map({ listed.contains($0.id) }) != true,
              let old = last.payload.removed.first(where: { $0.id == device }),
              // Its old ID signed for the new one, and only this device has the
              // keys of both.
              let id = choice.formerIDs.first(where: { listed.contains($0.key) && $0.value.contains(device) })?.key, try secrets.read(Self.keyName(id)) != nil else { return }
        let path = tree.lineage(of: last.id), first = tree.versions.first { path.contains($0.id) && $0.payload.devices.contains { $0.id == id } }
        try main.change { state in
            // With 0, none of the old ID's logs count (``Replacing``).
            state.replacing = .init(id: id, lastLog: old.lastLog, tag: old.tag, hasTwoHistories: old.lastLog == 0 && state.applied[device] ?? 0 > 0, since: now)
            // It makes that change again if the version loses.
            if let first, let new = first.payload.devices.first(where: { $0.id == id }),
               let before = first.payload.removed.first(where: { $0.id == first.payload.signer }), !state.pending.contains(where: { $0.name == first.name }) {
                state.pending.append(.init(change: .replace(old: before.id, lastLog: LastLog(number: before.lastLog, tag: before.tag), new: new), name: first.name, since: now))
            }
        }
    }

    /// Puts versions back that the store lost or damaged. Every device keeps
    /// them all, and a new one can't get in without them.
    func putBack(_ versions: [Keyring.Checked], in objects: VaultStore, atOnce: Bool = false) async throws {
        let listed = Set(try await objects.list(Keyring.prefix)), missing = versions.filter { !listed.contains($0.name) }
        if missing.isEmpty {
            if state.keyringMissingSince != nil { try main.change { $0.keyringMissingSince = nil } }
        } else if atOnce || listed.isEmpty || state.keyringMissingSince != nil {
            // The store may only be late. But without any version nobody can
            // get in, and another device may set up a second vault.
            guard let since = atOnce || listed.isEmpty ? .distantPast : state.keyringMissingSince, now.timeIntervalSince(since) > Self.putBackAfter else { return }
            for version in missing { do { try await objects.create(version.name, version.object) } catch ObjectStoreError.alreadyExists {} }
            // It may have lost blobs as well.
            try main.change { ($0.keyringMissingSince, $0.blobsCheckedAt) = (nil, nil) }
        } else {
            try main.change { $0.keyringMissingSince = now }
        }
        guard atOnce || now.timeIntervalSince(state.keyringCheckedAt ?? .distantPast) > Self.keyringCheckedEvery else { return }
        let byID = Dictionary(versions.map { ($0.id, $0) }) { first, _ in first }
        func isValid(_ version: Keyring.Checked) -> Bool {
            guard let parent = byID[version.payload.parent] else { return Keyring.isValidFirst(version, app: app.id) }
            return Keyring.isValidChild(version, of: parent)
        }
        for version in versions where listed.contains(version.name) {
            let object: Data
            do { object = try await objects.get(version.name) } catch is ObjectStoreError { continue }
            // Another wrapping of the same version is as good, with
            // signatures that hold.
            if let found = try? Keyring.decode(object), found.id == version.id, isValid(found) { continue }
            try await objects.delete(version.name)
            do { try await objects.create(version.name, version.object) } catch ObjectStoreError.alreadyExists {}
        }
        try main.change { $0.keyringCheckedAt = now }
    }

    /// Notes the devices that someone removed and that are listed all the
    /// same. This device sends nothing that they could read until the person
    /// removes them or says that they stay.
    private func hold(_ choice: KeyringTree.Choice, _ report: inout SyncReport) throws {
        guard let keyring else { return }
        // Some may be out since.
        let questions = questions(choice, state).filter { keyring.isCurrent($0.key) }, answered = state.answered.filter { keyring.isCurrent($0.key) }
        if state.questions != questions || state.answered != answered { try main.change { ($0.questions, $0.answered) = (questions, answered) } }
        report.heldFor = state.heldFor
    }

    private func questions(_ choice: KeyringTree.Choice, _ state: SyncState) -> [String: Set<String>] {
        choice.questions(for: state.device, answered: state.answered).filter { !state.oldIDs.contains($0.key) }
    }

    /// Keeps versions, which are never deleted, and returns the vault keys of
    /// the new ones for reading: something may have been written under one
    /// that lost. Call inside a change, with this device's ID set.
    @discardableResult
    func remember(_ versions: [Keyring.Checked], _ state: inout SyncState) throws -> [Data: SymmetricKey] {
        var keys: [Data: SymmetricKey] = [:]
        for version in versions where !state.versions.contains(version.id.hex) {
            try main.saveKeyring(version.payload.vault, version.name, version.object)
            state.versions.insert(version.id.hex)
            if version.payload.format > SyncFormat.version { state.newerVersions.insert(version.id.hex) }
            state.everyDevice.formUnion(version.payload.devices.map(\.id))
            guard let ring = try? Self.open(version, for: state, secrets) else { continue }
            state.names.merge(ring.details) { first, _ in first }
            keys.merge(ring.sealer.keys) { first, _ in first }
        }
        return keys
    }

    /// Forgets this device's changes that can't lose any more, and writes
    /// those whose versions lost again on top of the version followed, unless
    /// that would be void too.
    private func settle(_ changes: [PendingRecord], _ tree: KeyringTree, _ choice: KeyringTree.Choice) async throws {
        let lineage = tree.lineage(of: choice.version.id)
        func forget(_ pending: PendingRecord) throws { try main.change { state in state.pending.removeAll { $0.name == pending.name } } }
        for pending in changes {
            let written = tree.versions.first { $0.name == pending.name }
            if pending.isUncertain {
                if written == nil, now.timeIntervalSince(pending.since) < Self.leftoverAge { continue }
                try main.change { state in
                    if written == nil { state.pending.removeAll { $0.name == pending.name } }
                    for index in state.pending.indices where state.pending[index].name == pending.name { state.pending[index].isUncertain = false }
                }
                if written == nil { continue }
            }
            if let written, lineage.contains(written.id) {
                guard tree.isSettled(written.id, in: lineage) else { continue }
                try forget(pending)
                if case let .replace(old, _, _) = pending.change, old != device { try? secrets.remove(Self.keyName(old)) }
                continue
            }
            // Whoever used the recovery code chose who stays.
            if case .remove = pending.change, let written, choice.overruled.contains(written.id) { try forget(pending); continue }
            // It may be stolen.
            if case let .add(added, _) = pending.change, tree.isRemoved(added.id) { try forget(pending); continue }
            if isVoided { continue }
            do { try await writeKeyring(pending.change, again: pending.name) } catch SyncError.damaged where pending.change.isReplacement {
                // The keyring has no room for a new ID. This device waits.
            }
        }
    }

    /// Writes a version with a new vault key when a removed device has the one
    /// in use.
    private func changeKey() async throws {
        guard state.mustChangeKey, let keyring, let keys, keyring.isCurrent(device) else { return }
        guard let next = try? keyring.child(signer: device, keys: keys, now: now, newKey: SymmetricKey(size: .bits256), { _, _ in }) else { return }
        try await write(next, for: nil)
    }

    /// Whether the device that made a change would have made it again by now.
    private func isLate(_ date: Date) -> Bool { now.timeIntervalSince(date) > Self.patience }

    /// Removes the devices again whose removal lost, before this device writes
    /// anything that they could read. Where devices removed each other next to
    /// a version that won, they get a day to do it themselves.
    private func removeAgain(_ choice: KeyringTree.Choice) async throws {
        let removals = choice.lostRemovals.filter { $0.device.id != device && ($0.wasFollowed || $0.counts || isLate($0.at)) }
        if !removals.isEmpty { try await writeKeyring(.remove(removals.reduce(into: [:]) { $0[$1.device.id] = LastLog(number: $1.device.lastLog, tag: $1.device.tag) })) }
    }

    /// Makes an addition again that lost, when the device that made it hasn't
    /// for a day, and passes on the keys of versions that lost.
    private func passOn(_ tree: KeyringTree, _ choice: KeyringTree.Choice) async throws {
        if let lost = choice.lostAdditions.first(where: { isLate($0.version.payload.createdAt) }) {
            // A stolen device may have written a version whose key doesn't open.
            let details = try? Self.open(lost.version, for: state, secrets)?.details[lost.device.id]
            try await writeKeyring(.add(lost.device, details ?? .init(name: "", kind: "")))
            // Unless it doesn't fit any more.
            if keyring?.id != choice.version.id { return }
        }
        // Something may have been written under the key of a version that
        // lost. Devices added from now on need it to read that. While the
        // keyring is disputed, each passes on only its own: two sides that
        // pass on each other's would never end.
        guard let keyring, let keys, keyring.isCurrent(device) else { return }
        let missing = tree.versions.contains { version in
            guard !keyring.shared.contains(version.payload.keyID), keyring.sealer.keys[version.payload.keyID] != nil,
                  keyring.withheld[version.payload.keyID]?.contains(where: keyring.isCurrent) != true else { return false }
            return version.payload.signer == device || state.oldIDs.contains(version.payload.signer) || (!choice.isDisputed && isLate(version.payload.createdAt))
        }
        // Nobody misses it for sure, so it's no reason to stop.
        if missing, let next = try? keyring.child(signer: device, keys: keys, now: now, { _, _ in }) { try await write(next, for: nil) }
    }

    /// Writes a keyring version with `change` on top of the winning version,
    /// and keeps it pending until it can't lose any more. A change written
    /// again after its version, named `again`, lost always gets a new vault
    /// key. A change that makes no sense any more is dropped, and so is an
    /// addition that doesn't fit.
    func writeKeyring(_ change: PendingChange, again: String? = nil) async throws {
        guard let ring = keyring else { throw SyncError.notSetUp }
        let newKey = change.needsNewKey || again != nil ? SymmetricKey(size: .bits256) : nil
        var next: Keyring?
        switch change {
        case let .add(added, addedDetails):
            if let keys, ring.isCurrent(device), !ring.isCurrent(added.id), !ring.removed.contains(where: { $0.id == added.id }) {
                do {
                    next = try ring.child(signer: device, keys: keys, now: now, newKey: newKey) { payload, details in
                        payload.devices.append(added)
                        details[added.id] = addedDetails
                    }
                } catch SyncError.damaged {}
            }
        case let .remove(gone):
            // One may go on under a new ID by now.
            let lastLogs = gone.reduce(into: [String: LastLog]()) { result, entry in
                let id = currentID(of: entry.key, in: ring)
                if id != device { result[id] = id == entry.key ? entry.value : lastLog(of: id) }
            }
            if let (signer, keys) = try signer(in: ring), lastLogs.keys.contains(where: ring.isCurrent) {
                let base = try besideContested(lastLogs, ring, signer) ?? ring
                next = try base.child(signer: signer, keys: keys, now: now, newKey: newKey) { payload, _ in
                    for (id, lastLog) in lastLogs.sorted(by: { $0.key < $1.key }) {
                        // It may have had another ID then.
                        let known = [id] + (formerIDs[id] ?? [])
                        guard let listed = known.first(where: base.isCurrent) else { continue }
                        let last = listed == id ? lastLog : self.lastLog(of: listed)
                        Self.remove(listed, last.number, tag: last.tag, &payload)
                    }
                    if !rivals.isEmpty { payload.settles = rivals }
                }
            }
        case let .replace(old, lastLog, new):
            // Signed with the old ID's keys, which wait in the Keychain until
            // the version can't lose any more.
            if ring.isCurrent(old), !ring.isCurrent(new.id), let stored = try secrets.read(Self.keyName(old)) {
                next = try ring.child(signer: old, keys: PrivateKeys(serialized: stored), now: now, newKey: newKey) { payload, details in
                    details[new.id] = state.names[old] ?? details[old]
                    Self.remove(old, lastLog.number, tag: lastLog.tag, &payload)
                    payload.devices.append(new)
                }
            }
        }
        guard let next else {
            try main.change { state in state.pending.removeAll { $0.name == again } }
            return
        }
        try await write(next, for: change, again: again)
    }

    /// The ID and keys that this device signs a removal with: the new ones,
    /// once the keyring lists them while it's starting over.
    private func signer(in ring: Keyring) throws -> (id: String, keys: PrivateKeys)? {
        if let keys, ring.isCurrent(device) { return (device, keys) }
        guard state.catchUp == nil, state.rebuild?.former != nil, let id = state.replacing?.id, ring.isCurrent(id),
              let stored = try secrets.read(Self.keyName(id)) else { return nil }
        return (id, try PrivateKeys(serialized: stored))
    }

    /// The version to remove devices from when one of them began the side that
    /// this device is on, because it and others removed each other: the one
    /// before that. Then the removal voids that side, and all devices come
    /// together again. On top of it, the removal would be part of that side.
    ///
    /// `nil` when anyone else has changed who is in the vault on this side,
    /// because that would be undone too.
    private func besideContested(_ gone: [String: LastLog], _ ring: Keyring, _ signer: String) throws -> Keyring? {
        let ids = gone.keys.reduce(into: Set(gone.keys)) { $0.formUnion(formerIDs[$1] ?? []) }
        guard let vault = state.vault, let first = contested.first, ids.contains(first.payload.signer) else { return nil }
        let versions = try main.keyrings(vault).values.map(Keyring.decode), byID = Dictionary(versions.map { ($0.id, $0) }) { first, _ in first }
        // This device may have come since. Then it can't sign there.
        guard let before = byID[first.payload.parent], before.payload.devices.contains(where: { $0.id == signer }),
              var base = try Self.open(before, for: state, secrets) else { return nil }
        var next = ring.checked
        while next.id != before.id {
            guard let parent = byID[next.payload.parent] else { return nil }
            let isUnchanged = Set(next.payload.devices.map(\.id)) == Set(parent.payload.devices.map(\.id)) && next.payload.recovery == parent.payload.recovery
            guard isUnchanged || ids.contains(next.payload.signer) else { return nil }
            next = parent
        }
        base = base.adding(readKeys: ring.sealer.keys)
        base.withheld = ring.withheld
        base.knownKeys = ring.knownKeys
        // Whoever isn't on this side mustn't get the keys that it has.
        let unlisted = Set(before.payload.devices.map(\.id)).subtracting(ring.devices.map(\.id))
        for key in ring.sealer.keys.keys where !base.shared.contains(key) { base.withheld[key, default: []].formUnion(unlisted) }
        return base
    }

    /// The ID that a device of `ring` has now, or the one given.
    func currentID(of id: String, in ring: Keyring) -> String {
        ring.isCurrent(id) ? id : ring.devices.first { formerIDs[$0.id]?.contains(id) == true }?.id ?? id
    }

    func write(_ next: Keyring, for change: PendingChange?, again: String? = nil) async throws {
        guard let ring = keyring else { throw SyncError.notSetUp }
        // Noted first: the store may take the version and the app stop before
        // it hears of it.
        if let change {
            try main.change { state in
                state.pending.append(PendingRecord(change: change, name: next.name, isUncertain: true, since: now))
            }
        }
        try await VaultStore(base: store, vault: next.vault).create(next.name, next.object)
        try main.change { state in
            state.pending.removeAll { $0.name == again }
            for index in state.pending.indices where state.pending[index].name == next.name { state.pending[index].isUncertain = false }
        }
        try follow(next, after: ring)
    }

    /// Follows a version this device just wrote.
    func follow(_ next: Keyring, after ring: Keyring) throws {
        try main.change { state in
            state.keyring = next.object
            state.keyringSince = now
            if next.payload.keyID != ring.payload.keyID { state.mustChangeKey = false }
            try remember([next.checked], &state)
        }
        justWritten.append(next.checked)
        keyring = next.adding(readKeys: ring.sealer.keys)
    }

    /// The last log of a device that this one has read.
    func lastLog(of id: String) -> LastLog {
        let number = state.applied[id] ?? 0
        return LastLog(number: number, tag: state.tag(of: id, number))
    }

    static func remove(_ id: String, _ lastLog: Int, tag: Data? = nil, _ payload: inout Keyring.Payload) {
        guard let entry = payload.devices.first(where: { $0.id == id }) else { return }
        payload.devices.removeAll { $0.id == id }
        payload.removed.append(.init(id: id, keys: entry.keys, lastLog: lastLog, tag: tag))
    }
}
