import Crypto
import Foundation

/// Setting up a vault, and adding, removing and recovering devices.
extension SyncEngine {
    // MARK: Setting up

    /// The vaults for this app in the store, by vault ID, each with its
    /// version 1.
    func vaults() async throws -> [String: Keyring.Checked] {
        var result: [String: Keyring.Checked] = [:]
        for name in try await store.list(Keyring.prefix) {
            // keys/<vault>/1/<ID>
            let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4, Keyring.isDeviceID(parts[1]), parts[2] == "1" else { continue }
            let checked: Keyring.Checked
            do { checked = try Keyring.decode(await store.get(name)) } catch ObjectStoreError.notFound { continue } catch is SyncError { continue }
            guard checked.id.hex == parts[3], checked.payload.vault == parts[1], Keyring.isValidFirst(checked, app: app.id) else { continue }
            if let existing = result[parts[1]], existing.id.hex < checked.id.hex { continue }
            result[parts[1]] = checked
        }
        return result
    }

    /// Whether the store already has a vault for this app, so this device
    /// should join it.
    public func vaultExists() async throws -> Bool { try await !vaults().isEmpty }

    /// Sets up a vault with the entities on this device, as its first device.
    /// Call only once the person has confirmed that they saved the code: this
    /// is where uploading begins.
    ///
    /// - Parameter besidesOthers: set up another vault even if there is one,
    ///   such as when nobody can get into it any more.
    public func start(savedCode code: RecoveryCode, besidesOthers: Bool = false) async throws {
        try await exclusively {
            guard phase == .off || phase == .removed else { throw SyncError.alreadySetUp }
            if !besidesOthers { guard try await vaults().isEmpty else { throw SyncError.alreadySetUp } }
            let id = UUID().uuidString.lowercased(), keys = try PrivateKeys.generate(enclave: usesEnclave)
            let created = try Keyring.create(app: app.id, device: id, keys: keys, details: details, recovery: code.keys(app: app.id), now: now)
            try secrets.write(Self.keyName(id), keys.serialize())
            try await VaultStore(base: store, vault: created.vault).create(created.name, created.object)
            try main.change { state in
                state = SyncState(device: id)
                state.vault = created.vault
                state.keyring = created.object
                state.first = created.object
                try remember([created.checked], &state)
                state.setUpAt = now
                state.recoverySavedAt = now
                try main.sendEverythingAgain()
                try uploadEveryBlob()
            }
            self.keys = keys
            keyring = created
            _ = try await run()
        }
    }

    /// Puts every blob whose content is here in line to go up. Call inside a
    /// change.
    func uploadEveryBlob() throws {
        for reference in try main.referencedBlobs().compactMap({ BlobReference($0) }) where localFile(of: reference) != nil {
            try main.addUpload(reference.description, next: reference.chunks > 1 ? 0 : 1)
        }
    }

    /// During the first day after setting up a vault, looks for another one:
    /// another of the person's devices may have set one up at the same moment
    /// (docs/FORMAT.md, "Two vaults").
    func lookForOtherVaults(_ report: inout SyncReport) async throws {
        guard let setUpAt = state.setUpAt, now.timeIntervalSince(setUpAt) < 86400, let vault = state.vault,
              let mine = try state.first.map(Keyring.decode)?.id.hex else { return }
        let others = try await vaults().filter { $0.key != vault }.map { (vault: $0.key, id: $0.value.id.hex) }
        guard let other = others.min(by: { $0.id < $1.id }) else { return }
        report.otherVault = OtherVault(vault: other.vault, wins: other.id < mine)
    }

    static func nonce() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    // MARK: Adding a device: the new device

    /// Starts joining with the code the other device shows. Nothing on this
    /// device changes until it has joined. Then call ``continueJoining(with:)``
    /// every few seconds until it returns `joined`.
    ///
    /// - Parameter keepingEdits: whether what's on this device goes into the
    ///   vault. In a vault this device was in before, that's the edits that
    ///   hadn't gone out; otherwise everything. Without it, joining deletes
    ///   what's here. Download ``blobsElsewhere()`` first when it moves to
    ///   another vault, because the blobs only in the old one stay there.
    public func requestToJoin(with code: PairingCode, keepingEdits: Bool = false) async throws {
        let id = UUID().uuidString.lowercased(), keys = try PrivateKeys.generate(enclave: usesEnclave)
        let request = try Wire.encode(PairRequest(device: .init(id: id, keys: keys.publicKeys, addedAt: now), details: details, nonce: Self.nonce()))
        let commit = try Wire.encode(PairCommit(hash: Data(SHA256.hash(data: request))))
        do { try await store.create(code.name("commit"), code.protect(commit, as: "commit")) } catch ObjectStoreError.alreadyExists {
            throw SyncError.codeExpired
        }
        joining = Joining(code: code, keepingEdits: keepingEdits, startedAt: now, id: id, keys: keys, request: request)
    }

    /// Goes on with joining: sends the request once the other device made its
    /// offer, then waits for the person to confirm the number on both.
    public func continueJoining(with code: PairingCode) async throws -> JoinProgress {
        guard var joining, joining.code == code else { throw SyncError.notSetUp }
        guard now.timeIntervalSince(joining.startedAt) < PairingCode.lifetime else {
            self.joining = nil
            throw SyncError.codeExpired
        }
        if joining.offer == nil {
            guard let offer = try await read(code, "offer") else { return .waiting }
            guard let decoded = try? Wire.decode(PairOffer.self, from: offer), Keyring.isDeviceID(decoded.vault),
                  decoded.keyring.count == 32 else { throw SyncError.untrusted("offer") }
            // Kept before the request goes out: whoever reads the request may
            // not change the offer afterwards.
            joining.offer = offer
            self.joining = joining
        }
        guard let offerBytes = joining.offer, let offer = try? Wire.decode(PairOffer.self, from: offerBytes) else { throw SyncError.untrusted("offer") }
        if !joining.hasSentRequest {
            do { try await store.create(code.name("request"), code.protect(joining.request, as: "request")) } catch ObjectStoreError.alreadyExists {}
            self.joining?.hasSentRequest = true
        }
        guard self.joining?.isConfirmed == true else { return .confirm(confirmationNumber(offer: offerBytes, request: joining.request)) }
        guard let replyBytes = try await read(code, "reply") else { return .waitingForApproval }
        guard let reply = try? Wire.decode(PairReply.self, from: replyBytes), reply.requester == joining.keys.publicKeys else {
            throw SyncError.untrusted("reply")
        }
        // The reply's version must be in the offer's vault and descend from
        // the offer's version, which the confirmation number covers.
        let vault = VaultStore(base: store, vault: offer.vault), top: Keyring.Checked, history: [Keyring.Checked]
        do {
            top = try Keyring.decode(await vault.get(Keyring.name(reply.version, reply.id)))
            history = try await self.history(of: top, in: vault)
        } catch ObjectStoreError.notFound { return .waitingForApproval }
        guard top.id == reply.id, top.version == reply.version, top.payload.vault == offer.vault, top.payload.app == app.id else {
            throw SyncError.untrusted("reply")
        }
        guard history.contains(where: { $0.id == offer.keyring }), let first = history.last else { throw SyncError.untrusted("reply") }
        let versions = try await versions(from: first, in: vault)
        let ring = try Keyring.open(top, reader: joining.id, keys: joining.keys)
        try await exclusively { try join(joining, ring, versions: versions, catchUp: reply.applied) }
        self.joining = nil
        try? await store.delete(code.name("reply"))
        return .joined
    }

    /// Call once the person says that the other device shows the same number.
    /// Until then this device doesn't join, whatever the store says.
    public func confirmJoining(with code: PairingCode) throws {
        guard joining?.code == code, joining?.hasSentRequest == true else { throw SyncError.notSetUp }
        joining?.isConfirmed = true
    }

    /// Stops joining. Nothing on this device has changed.
    public func cancelJoining() async {
        guard let code = joining?.code else { return }
        joining = nil
        for purpose in ["commit", "request"] { try? await store.delete(code.name(purpose)) }
    }

    /// A version and those it descends from, back to version 1. Each names
    /// the one before by its hash, so one that is trusted vouches for the
    /// rest.
    private func history(of version: Keyring.Checked, in vault: VaultStore) async throws -> [Keyring.Checked] {
        var result = [version], child = version
        while child.version > 1 {
            let parent = try Keyring.decode(await vault.get(Keyring.name(child.version - 1, child.payload.parent)))
            guard parent.id == child.payload.parent, Keyring.isValidChild(child, of: parent) else { throw SyncError.untrusted("keys") }
            result.append(parent)
            child = parent
        }
        return result
    }

    private func join(_ joining: Joining, _ ring: Keyring, versions: [Keyring.Checked], catchUp: [String: Int]) throws {
        try secrets.write(Self.keyName(joining.id), joining.keys.serialize())
        try main.change { state in
            let old = state
            state = SyncState(device: joining.id)
            state.vault = ring.vault
            state.keyring = ring.object
            state.first = versions.first?.object
            try remember(versions, &state)
            state.recoverySavedAt = KeyringTree(versions, acks: [:]).recoverySince(ring.id)
            state.catchUp = catchUp
            if joining.keepingEdits {
                // What's here stays under the old ID until the vault's
                // entities are read (``rebuild(_:)``).
                state.device = old.device
                state.replacing = .init(id: joining.id, lastLog: 0)
                var former: SyncState.Replacing?
                // Unless it joined from outside and hasn't read the vault yet.
                if old.vault == ring.vault, old.rebuild == nil || old.rebuild?.former != nil {
                    let id = old.former ?? old.device
                    former = .init(id: id, lastLog: ring.removed.first { $0.id == id }?.lastLog ?? .max)
                }
                state.rebuild = .init(former: former)
            } else {
                try main.removeAllEntities()
                try main.removeAllUploads()
            }
        }
        if joining.keepingEdits { keys = try secrets.read(Self.keyName(device)).map { try PrivateKeys(serialized: $0) } } else {
            keys = joining.keys
            try Self.sweepBlobs(folder: folder, main)
        }
        keyring = ring
    }

    /// A pairing message, opened with the code; nil while it isn't there.
    private func read(_ code: PairingCode, _ purpose: String) async throws -> Data? {
        let sealed: Data
        do { sealed = try await store.get(code.name(purpose)) } catch ObjectStoreError.notFound { return nil }
        do { return try code.open(sealed, as: purpose) } catch { throw SyncError.untrusted(purpose) }
    }

    // MARK: Adding a device: the one in the vault

    /// While this device shows a code: answers the new device's commitment
    /// with an offer, then returns its request once it arrives, for the
    /// person to compare the numbers and approve it. Call it every few
    /// seconds.
    public func joinRequest(for code: PairingCode, offeredAt: Date) async throws -> JoinRequest? {
        guard now.timeIntervalSince(offeredAt) < PairingCode.lifetime else {
            try? await cancelOffer(code)
            throw SyncError.codeExpired
        }
        guard phase == .on, let keyring else { throw SyncError.notSetUp }
        guard let commitBytes = try await read(code, "commit") else { return nil }
        guard let commit = try? Wire.decode(PairCommit.self, from: commitBytes) else { throw SyncError.untrusted("commit") }
        guard let offering = offers[code.place] else {
            let offer = try Wire.encode(PairOffer(vault: keyring.vault, keyring: keyring.id, nonce: Self.nonce()))
            // Only the first commitment counts, so note it before the offer
            // can be seen.
            offers[code.place] = Offering(commit: commitBytes, offer: offer, keyring: keyring.id)
            do { try await store.create(code.name("offer"), code.protect(offer, as: "offer")) } catch {
                offers[code.place] = nil
                throw error
            }
            return nil
        }
        guard offering.commit == commitBytes else {
            try? await cancelOffer(code)
            throw SyncError.untrusted("commit")
        }
        guard let requestBytes = try await read(code, "request") else { return nil }
        guard Data(SHA256.hash(data: requestBytes)) == commit.hash, let request = try? Wire.decode(PairRequest.self, from: requestBytes),
              Keyring.isDeviceID(request.device.id), !keyring.isCurrent(request.device.id),
              !keyring.removed.contains(where: { $0.id == request.device.id }) else {
            try? await cancelOffer(code)
            throw SyncError.untrusted("request")
        }
        return JoinRequest(name: request.details.name, kind: request.details.kind,
                           confirmation: confirmationNumber(offer: offering.offer, request: requestBytes),
                           device: request.device, bytes: requestBytes)
    }

    /// Adds the device. Call only after the person compared the numbers and
    /// approved the device by name.
    public func approve(_ request: JoinRequest, for code: PairingCode, offeredAt: Date) async throws {
        guard now.timeIntervalSince(offeredAt) < PairingCode.lifetime else { throw SyncError.codeExpired }
        // Not read from the store again: these are the bytes the number the
        // person compared was made from.
        guard let offering = offers[code.place], confirmationNumber(offer: offering.offer, request: request.bytes) == request.confirmation else {
            throw SyncError.untrusted("request")
        }
        try await exclusively {
            // The new device starts from what the others know.
            _ = try await run()
            // The new device trusts only what descends from the version it
            // was offered. When that one lost meanwhile, it needs a new code.
            guard let vault = state.vault, let followed = keyring?.checked else { throw SyncError.notSetUp }
            let versions = try main.keyrings(vault).values.map(Keyring.decode).sorted { $0.version < $1.version }
            guard KeyringTree(versions, acks: [:]).lineage(of: followed.id).contains(offering.keyring) else { throw SyncError.codeExpired }
            var added = request.device
            added.addedAt = now
            try await writeKeyring(.add(added, .init(name: request.name, kind: request.kind)))
            guard let keyring, keyring.isCurrent(added.id) else { throw SyncError.notSetUp }
            let reply = PairReply(version: keyring.version, id: keyring.id, requester: added.keys, applied: state.applied)
            try await store.create(code.name("reply"), code.protect(Wire.encode(reply), as: "reply"))
        }
        for purpose in ["commit", "offer", "request"] { try? await store.delete(code.name(purpose)) }
        offers[code.place] = nil
    }

    /// Makes a code useless, whether or not anyone used it.
    public func cancelOffer(_ code: PairingCode) async throws {
        offers[code.place] = nil
        for purpose in ["commit", "offer", "request", "reply"] { try await store.delete(code.name(purpose)) }
    }

    // MARK: Devices

    public func devices() -> [SyncDevice] {
        guard let keyring else { return [] }
        return keyring.devices.map { entry in
            let details = keyring.details[entry.id]
            return SyncDevice(
                id: entry.id, name: details?.name ?? "", kind: details?.kind ?? "", isThisDevice: entry.id == device, addedAt: entry.addedAt,
                lastSynced: entry.id == device ? state.lastSynced : state.seen[entry.id]?.body.at)
        }.sorted { ($0.isThisDevice ? 0 : 1, $0.addedAt, $0.id) < ($1.isThisDevice ? 0 : 1, $1.addedAt, $1.id) }
    }

    /// Removes a device: it reads nothing written afterwards, and nothing it
    /// writes counts. Its edits that this device has read stay. Returns what
    /// syncing before and after brought.
    ///
    /// The device keeps what it had, and while it can still reach the store,
    /// it can open the blobs that went up before.
    @discardableResult
    public func remove(_ id: String) async throws -> SyncReport {
        try await exclusively {
            guard id != device else { throw SyncError.notSetUp }
            // Read as much as possible of what it wrote before drawing the line.
            var report = try await run()
            guard phase == .on, !report.isWaitingForKeyring else { throw SyncError.notSetUp }
            try await writeKeyring(.remove([id: state.applied[id] ?? 0]))
            let after = try await run()
            report.changed.formUnion(after.changed)
            report.revived.formUnion(after.revived)
            report.rejected.formUnion(after.rejected)
            return report
        }
    }

    // MARK: Recovery

    /// Changes the recovery code, which needs the current one. The old code
    /// then opens only what was written before.
    public func changeRecoveryCode(from current: RecoveryCode, to new: RecoveryCode) async throws {
        try await exclusively {
            _ = try await run()
            guard phase == .on, let keyring else { throw SyncError.notSetUp }
            guard try keyring.payload.recovery == current.keys(app: app.id).publicKeys else { throw SyncError.wrongCode }
            guard current != new else { return }
            let id = UUID().uuidString.lowercased()
            try secrets.write("recovery/\(id)/current", Data(current.text.utf8))
            try secrets.write("recovery/\(id)/new", Data(new.text.utf8))
            try await writeKeyring(.recovery(id))
            try main.change { $0.recoverySavedAt = now }
            _ = try await run()
        }
    }

    private struct Recovered {
        var vault: VaultStore
        var tree: KeyringTree
        /// The version the vault's devices follow, or the one before the fork
        /// they can't settle, opened with the recovery key.
        var ring: Keyring
    }

    /// The vault this code opens.
    private func findVault(_ recovery: PrivateKeys) async throws -> Recovered {
        var best: (vault: VaultStore, anchor: Keyring.Checked)?
        for vault in try await vaults().keys.sorted() {
            let scoped = VaultStore(base: store, vault: vault)
            let names = try await scoped.list(Keyring.prefix).compactMap { name in Keyring.parse(name).map { (name, $0) } }
            // The store can't make up a version this code proves, and through
            // its parent ID it vouches for the ones before.
            for (name, parsed) in names.sorted(by: { ($1.1.version, $0.0) < ($0.1.version, $1.0) }) {
                if let best, best.anchor.version >= parsed.version { break }
                guard let checked = try? Keyring.decode(await scoped.get(name)), checked.id.hex == parsed.id, checked.version == parsed.version,
                      checked.payload.vault == vault, checked.payload.app == app.id, checked.payload.recovery == recovery.publicKeys,
                      let proof = checked.signed.recoveryProof,
                      recovery.publicKeys.verify(proof, over: Keyring.message(checked.signed.payload)) else { continue }
                best = (scoped, checked)
                break
            }
        }
        guard let best else { throw SyncError.wrongCode }
        let anchor = best.anchor, history: [Keyring.Checked]
        do { history = try await self.history(of: anchor, in: best.vault) } catch ObjectStoreError.notFound { throw SyncError.incomplete }
        let first = history[history.count - 1], versions = try await versions(from: first, in: best.vault)
        func open(_ version: Keyring.Checked) throws -> Keyring { try Keyring.open(version, reader: Keyring.recoveryID, keys: recovery) }
        // Something may have been written under a version that lost.
        let readKeys = versions.reduce(into: [:]) { result, version in result.merge((try? open(version))?.sealer.keys ?? [:]) { first, _ in first } }
        var ignored = SyncReport()
        let acks = try await readAcks(versions, best.vault, open(anchor).adding(readKeys: readKeys), known: [:], &ignored)
        let tree = KeyringTree(versions, acks: acks), last: Keyring.Checked
        switch tree.outcome() {
        case .follow(let version): last = version
        case .stalemate(let version): last = version
        case nil: throw SyncError.wrongCode
        }
        // The code was changed since, or its version lost.
        guard last.payload.recovery == recovery.publicKeys, tree.lineage(of: last.id).contains(anchor.id) else { throw SyncError.wrongCode }
        guard last.payload.format <= SyncFormat.version else { throw SyncError.needsNewerApp }
        return Recovered(vault: best.vault, tree: tree, ring: try open(last).adding(readKeys: readKeys))
    }

    /// Opens the vault with the recovery code, without another device, and
    /// adds this one. Removes the others, which recovering means are lost,
    /// except those in `keeping`. Also settles a keyring stalemate.
    ///
    /// What's on this device is replaced by the vault's. When this device was
    /// in the vault, its edits that hadn't gone out stay.
    ///
    /// - Parameters:
    ///   - keepingEdits: whether what's on a device from outside the vault
    ///     goes into it.
    ///   - acceptingLosses: go on even if the store misses some of what the
    ///     devices wrote. Without it that throws ``SyncError/incomplete``: a
    ///     store that syncs slowly may still show it later, and what a
    ///     removed device wrote can't be read afterwards.
    @discardableResult
    public func recover(with code: RecoveryCode, keeping: Set<String> = [], keepingEdits: Bool = false,
                        acceptingLosses: Bool = false) async throws -> SyncReport {
        try await exclusively {
            let recovery = try code.keys(app: app.id)
            let found = try await findVault(recovery), opened = found.ring
            // Read everything with the recovery key first.
            let id = UUID().uuidString.lowercased()
            let fresh = try freshReplica(id)
            defer { discard(fresh) }
            var report = SyncReport()
            let session = Session(ring: opened, objects: found.vault, versions: Set(found.tree.versions.map(\.id.hex)))
            try await readLogs(session, into: fresh, &report)
            let expected = try await markers(session, after: [:], &report).values.map(\.body.applied)
            guard acceptingLosses || (!report.isWaitingForKeyring && expected.allSatisfy { session.reaches(fresh.state.applied, $0) }) else {
                throw SyncError.incomplete
            }

            let keys = try PrivateKeys.generate(enclave: usesEnclave)
            let joined = try opened.child(signer: Keyring.recoveryID, keys: recovery, now: now, newKey: SymmetricKey(size: .bits256)) { payload, details in
                for old in payload.devices.map(\.id) where !keeping.contains(old) || old == device {
                    Self.remove(old, fresh.state.applied[old] ?? 0, &payload, &details)
                }
                payload.devices.append(.init(id: id, keys: keys.publicKeys, addedAt: now))
                details[id] = self.details
            }
            try secrets.write(Self.keyName(id), keys.serialize())
            // What the removed devices wrote counts only through a snapshot
            // from now on, so that goes up first.
            var objects: [(name: String, body: Data)] = []
            _ = try makeSnapshot(of: fresh, by: id) { objects.append(($0, $1)) }
            for (name, body) in objects { try await found.vault.create(name, Self.seal(body, name: name, as: id, keys, joined)) }
            try await found.vault.create(joined.name, joined.object)
            let wasHere = state.vault == joined.vault
            let kept: Kept = wasHere ? .unsent(after: fresh.state.applied[state.former ?? device] ?? 0) : keepingEdits ? .everything : .nothing
            try install(fresh, keeping: kept, &report) { state in
                let setUp = state.recoverySavedAt
                state = SyncState(device: id)
                state.vault = joined.vault
                state.keyring = joined.object
                state.first = found.tree.versions.first?.object
                try remember(found.tree.versions + [joined.checked], &state)
                state.recoverySavedAt = wasHere ? setUp : found.tree.recoverySince(opened.id)
            }
            self.keys = keys
            keyring = joined
            let after = try await run()
            report.changed.formUnion(after.changed)
            return report
        }
    }
}
