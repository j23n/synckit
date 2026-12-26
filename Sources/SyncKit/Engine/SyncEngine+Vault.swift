import Automerge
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

    /// Whether another store has the vault that this device is in, such as a
    /// folder that the person moved and picked again.
    public func isVault(in other: any ObjectStore) async throws -> Bool {
        guard let vault = state.vault else { return false }
        return try await !other.list("keys/\(vault)/").isEmpty
    }

    /// Sets up a vault with the entities on this device, as its first device.
    /// Call only once the person has confirmed that they saved the code: this
    /// is where uploading begins.
    ///
    /// When it throws and ``phase`` is `on`, the vault is set up here and only
    /// the first sync failed: the code counts, and ``sync()`` goes on.
    ///
    /// - Parameters:
    ///   - besidesOthers: set up another vault even if there is one, such as
    ///     when nobody can get into it any more. A device that is in one leaves
    ///     it, such as when the recovery code is lost. Then ``sync()``, remove
    ///     the other devices so that they learn of it, and download
    ///     ``blobsElsewhere()`` first, because the blobs only in the old vault
    ///     stay there.
    ///   - syncs: whether it returns only after the first sync, which sends the
    ///     whole library and may take minutes. With `false`, call ``sync()``
    ///     right afterwards: until then nothing is in the store.
    public func start(savedCode code: RecoveryCode, besidesOthers: Bool = false, syncs: Bool = true) async throws {
        try await exclusively {
            guard phase == .off || phase == .removed || (phase == .on && besidesOthers) else { throw SyncError.alreadySetUp }
            if !besidesOthers { guard try await vaults().isEmpty else { throw SyncError.alreadySetUp } }
            let (id, keys) = try newIdentity()
            let created = try Keyring.create(app: app.id, keys: keys, details: details, recovery: code.keys(app: app.id), now: now)
            try secrets.write(Self.keyName(id), keys.serialize())
            try main.change { state in
                let old = state
                state = SyncState(device: id)
                state.leftVaults = old.leftVaults.union(old.vault.map { [$0] } ?? [])
                // What waits there is from before, for another vault.
                try main.takeBack(prefix: "")
                // It goes up at the beginning of the first sync.
                state.mustCreateVault = true
                state.keyringSince = now
                state.vault = created.vault
                state.keyring = created.object
                state.first = created.object
                try remember([created.checked], &state)
                state.setUpAt = now
                state.recoverySavedAt = now
                // The new vault begins with what's here, without what was
                // erased. A device that joins may still have that.
                try main.sendEverythingAgain()
                try upload { _ in true }
            }
            self.keys = keys
            keyring = created
            actor = Self.newActor(id)
            if syncs { _ = try await run() }
        }
    }

    /// Turns sync off on this device. It keeps its entities and the blobs that
    /// are on it, and can go on editing them. The vault and the other devices
    /// stay as they are: they still list this one until it's removed there.
    ///
    /// First ``sync()``, so that the others get the last edits, and download
    /// ``blobsElsewhere()``, because this device can't fetch them afterwards.
    ///
    /// To sync again, it joins the vault as a new device
    /// (``requestToJoin(with:keepingEdits:)``) or recovers it. With
    /// `keepingEdits`, what it hadn't sent and what it changed meanwhile goes
    /// along. When no other device is in the vault, only the recovery code
    /// opens it.
    ///
    /// Throws ``SyncError/notReady`` while this device is still reading what
    /// the vault has.
    public func turnOff() async throws {
        try await exclusively {
            _ = try readyKeyring()
            guard state.rebuild == nil, state.replacing == nil else { throw SyncError.notReady }
            try main.change { state in
                let old = state
                state = old.outside()
                state.names = old.names
                state.leftVaults = old.leftVaults
                // Their keys stay in the Keychain, for what only they open.
                state.oldIDs = old.oldIDs + [old.device]
                // What waits there is signed by the old ID. The entities have
                // it all.
                try main.takeBack(prefix: "")
            }
            (keys, keyring, joinedWith) = (nil, nil, nil)
            (rivals, contested, formerIDs, isVoided, justWritten, offers) = ([], [], [:], false, [], [:])
            actor = Self.newActor(device)
        }
    }

    /// Puts the blobs whose content is here in line to go up. Call inside a
    /// change.
    func upload(where isWanted: (BlobReference) -> Bool) throws {
        // A library that was never in a vault has all of them in line.
        let waiting = try main.untouchedUploads()
        for blob in try main.referencedBlobs() where !waiting.contains(blob) {
            guard let reference = BlobReference(blob), isWanted(reference), isOnDevice(reference) else { continue }
            try main.addUpload(blob)
        }
    }

    /// During the first day after setting up a vault, looks for another one:
    /// another of the person's devices may have set one up at the same moment
    /// (docs/FORMAT.md, "Two vaults").
    func lookForOtherVaults(_ report: inout SyncReport) async throws {
        guard let setUpAt = state.setUpAt, now.timeIntervalSince(setUpAt) < 86400, let vault = state.vault,
              let mine = try state.first.map(Keyring.decode)?.id.hex else { return }
        let others = try await vaults().filter { $0.key != vault && !state.leftVaults.contains($0.key) }.map { (vault: $0.key, id: $0.value.id.hex) }
        guard let other = others.min(by: { $0.id < $1.id }) else { return }
        report.otherVault = OtherVault(vault: other.vault, wins: other.id < mine)
    }

    /// The ID this device takes in a vault: the one its edits have had since
    /// before it was in any, so that they still say who made them. Another once
    /// it was used.
    private func newIdentity() throws -> (id: String, keys: PrivateKeys) {
        if state.vault == nil, state.former == nil, !state.hasOfferedID, let stored = try secrets.read(Self.keyName(device)) {
            // The Keychain remembers it when the folder goes back.
            let offered = "offered/\(device)"
            if try secrets.read(offered) == nil {
                try secrets.write(offered, Data([1]))
                return (device, try PrivateKeys(serialized: stored))
            }
        }
        let keys = try PrivateKeys.generate(enclave: usesEnclave)
        return (keys.publicKeys.deviceID, keys)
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
    ///
    /// When it throws because the store can't be reached, call it again with
    /// the same code.
    public func requestToJoin(with code: PairingCode, keepingEdits: Bool) async throws {
        if var joining, joining.code == code {
            joining.keepingEdits = keepingEdits
            self.joining = joining
            return joining.hasSentCommit ? () : try await sendCommit(joining)
        }
        let (id, keys) = try newIdentity()
        try main.change { $0.hasOfferedID = true }
        let request = try Wire.encode(PairRequest(device: .init(id: id, keys: keys.publicKeys, addedAt: now), details: details, nonce: Self.nonce()))
        let commit = try Wire.encode(PairCommit(hash: Data(SHA256.hash(data: request))))
        let joining = Joining(code: code, keepingEdits: keepingEdits, startedAt: now, id: id, keys: keys, request: request, commit: commit)
        self.joining = joining
        try await sendCommit(joining)
    }

    private func sendCommit(_ joining: Joining) async throws {
        do { try await store.create(joining.code.name("commit"), joining.code.protect(joining.commit, as: "commit")) } catch ObjectStoreError.alreadyExists {
            // Another device used the code, unless an earlier call got through.
            guard try await read(joining.code, "commit") == joining.commit else {
                if self.joining?.id == joining.id { self.joining = nil }
                throw SyncError.codeExpired
            }
        }
        _ = try stillJoining(joining)
        self.joining?.hasSentCommit = true
    }

    /// Goes on with joining: sends the request once the other device made its
    /// offer, then waits for the person to confirm the number on both.
    public func continueJoining(with code: PairingCode) async throws -> JoinProgress {
        if joining == nil, joinedWith == code { return .joined }
        guard var joining, joining.code == code, joining.hasSentCommit else { throw SyncError.notSetUp }
        guard now.timeIntervalSince(joining.startedAt) < PairingCode.lifetime else {
            self.joining = nil
            throw SyncError.codeExpired
        }
        if joining.offer == nil {
            guard let offer = try await read(code, "offer") else { return try await isRefused(joining) ? .refused : .waiting }
            guard let decoded = try? Wire.decode(PairOffer.self, from: offer), Keyring.isDeviceID(decoded.vault),
                  decoded.keyring.count == 32 else { throw SyncError.untrusted("offer") }
            // Kept before the request goes out: whoever reads the request may
            // not change the offer afterwards.
            joining = try stillJoining(joining)
            joining.offer = joining.offer ?? offer
            self.joining = joining
        }
        guard let offerBytes = joining.offer, let offer = try? Wire.decode(PairOffer.self, from: offerBytes) else { throw SyncError.untrusted("offer") }
        if !joining.hasSentRequest {
            do { try await store.create(code.name("request"), code.protect(joining.request, as: "request")) } catch ObjectStoreError.alreadyExists {}
            _ = try stillJoining(joining)
            self.joining?.hasSentRequest = true
        }
        guard self.joining?.isConfirmed == true else {
            return try await isRefused(joining) ? .refused : .confirm(confirmationNumber(offer: offerBytes, request: joining.request))
        }
        guard let replyBytes = try await read(code, "reply") else { return try await isRefused(joining) ? .refused : .waitingForApproval }
        guard let reply = try? Wire.decode(PairReply.self, from: replyBytes), reply.requester == joining.keys.publicKeys, reply.isSound else {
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
        try await exclusively {
            // Another call may have joined, or the person cancelled it.
            if joinedWith == code { return }
            try join(stillJoining(joining), ring, versions: versions, catchUp: reply.applied)
            self.joining = nil
            joinedWith = code
        }
        try? await store.delete(code.name("reply"))
        return .joined
    }

    /// Whether the other device said no. Then this one stops joining. Only its
    /// message counts: the store may show the others late, or not any more.
    private func isRefused(_ joining: Joining) async throws -> Bool {
        guard try await read(joining.code, "refusal") != nil else { return false }
        for purpose in ["commit", "request", "refusal"] { try? await store.delete(joining.code.name(purpose)) }
        if self.joining?.id == joining.id { self.joining = nil }
        return true
    }

    /// The keyring, once this device has read what the vault had when it came.
    private func readyKeyring() throws -> Keyring {
        guard let keyring, phase != .off else { throw SyncError.notSetUp }
        guard phase != .removed else { throw SyncError.removed }
        guard phase == .on else { throw SyncError.notReady }
        return keyring
    }

    /// The state of joining now, after waiting for the store.
    private func stillJoining(_ joining: Joining) throws -> Joining {
        guard let current = self.joining, current.id == joining.id else { throw SyncError.notSetUp }
        return current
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
            let parent = try Keyring.decode(await versionObject(Keyring.name(child.version - 1, child.payload.parent), in: vault))
            guard parent.id == child.payload.parent, Keyring.isValidChild(child, of: parent) else { throw SyncError.untrusted("keys") }
            result.append(parent)
            child = parent
        }
        return result
    }

    private func join(_ joining: Joining, _ ring: Keyring, versions: [Keyring.Checked], catchUp: [String: Int]) throws {
        let readKeys = state.vault == ring.vault ? keyring?.sealer.keys : nil
        try secrets.write(Self.keyName(joining.id), joining.keys.serialize())
        try main.change { state in
            let old = state
            state = SyncState(device: joining.id)
            if old.vault == ring.vault { state.oldIDs = old.oldIDs + [old.device] }
            state.leftVaults = old.leftVaults.union(old.vault.map { [$0] } ?? []).subtracting([ring.vault])
            state.vault = ring.vault
            state.keyring = ring.object
            state.keyringSince = now
            state.first = versions.first?.object
            try remember(versions, &state)
            state.recoverySavedAt = KeyringTree(versions, acks: [:]).recoverySince(ring.id)
            state.catchUp = catchUp
            // What was erased in another vault, or on a side of this one that
            // lost, says nothing here. The vault's snapshots list the rest.
            try main.forgetErased()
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
                for id in try main.livingIDs(kind: nil) { try main.noteChange(id) }
                try main.removeAllEntities()
                try main.removeAllUploads()
            }
        }
        // What this device wrote before may not be here any more, but
        // elsewhere.
        actor = Self.newActor(joining.id)
        keyring = ring.adding(readKeys: readKeys ?? [:])
        // Until then it keeps the old ID, and its keys.
        if !joining.keepingEdits {
            keys = joining.keys
            Self.sweepBlobs(folder: folder, main, besides: attaching)
        }
    }

    /// A pairing message, opened with the code; nil while it isn't there.
    private func read(_ code: PairingCode, _ purpose: String) async throws -> Data? {
        let sealed: Data
        do { sealed = try await store.get(code.name(purpose)) } catch ObjectStoreError.notFound { return nil }
        guard sealed.count <= 1_000_000 else { throw SyncError.untrusted(purpose) }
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
        guard !voidPlaces.contains(code.place) else { throw SyncError.codeExpired }
        let keyring = try readyKeyring()
        guard let commitBytes = try await read(code, "commit") else { return nil }
        guard let commit = try? Wire.decode(PairCommit.self, from: commitBytes) else { throw SyncError.untrusted("commit") }
        // Only the first commitment counts, so it's noted before the offer can
        // be seen.
        let offering = try offers[code.place] ?? Offering(
            commit: commitBytes, offer: Wire.encode(PairOffer(vault: keyring.vault, keyring: keyring.id, nonce: Self.nonce())), keyring: keyring.id)
        if !offering.isSent {
            offers[code.place] = offering
            do { try await store.create(code.name("offer"), code.protect(offering.offer, as: "offer")) } catch ObjectStoreError.alreadyExists {
                // An earlier call got through, or someone else has the code.
                guard try await read(code, "offer") == offering.offer else {
                    try? await cancelOffer(code)
                    throw SyncError.untrusted("offer")
                }
            }
            offers[code.place]?.isSent = true
            return nil
        }
        guard offering.commit == commitBytes else {
            try? await cancelOffer(code)
            throw SyncError.untrusted("commit")
        }
        guard let requestBytes = try await read(code, "request") else { return nil }
        guard Data(SHA256.hash(data: requestBytes)) == commit.hash, let request = try? Wire.decode(PairRequest.self, from: requestBytes),
              request.device.hasOwnID, !keyring.isCurrent(request.device.id) || offering.approved == request.device.id,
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
            // It checks every version since the first.
            if let session { try await putBack(versions, in: VaultStore(base: store, vault: session.ring.vault), atOnce: true) }
            var added = request.device
            added.addedAt = now
            offers[code.place]?.approved = added.id
            // It's there already when only the reply failed.
            if keyring?.isCurrent(added.id) != true { try await writeKeyring(.add(added, .init(name: request.name, kind: request.kind))) }
            guard let keyring, keyring.isCurrent(added.id) else { throw SyncError.notReady }
            let reply = PairReply(version: keyring.version, id: keyring.id, requester: added.keys, applied: state.applied)
            do { try await store.create(code.name("reply"), code.protect(Wire.encode(reply), as: "reply")) } catch ObjectStoreError.alreadyExists {}
        }
        voidPlaces.insert(code.place)
        offers[code.place] = nil
        for purpose in ["commit", "offer", "request"] { try? await store.delete(code.name(purpose)) }
    }

    /// Makes a code useless, whether or not anyone used it.
    public func cancelOffer(_ code: PairingCode) async throws {
        voidPlaces.insert(code.place)
        // Only a device that has used the code waits for an answer.
        if offers.removeValue(forKey: code.place) != nil {
            do { try await store.create(code.name("refusal"), code.protect(Data(), as: "refusal")) } catch ObjectStoreError.alreadyExists {}
        }
        for purpose in ["commit", "offer", "request", "reply"] { try await store.delete(code.name(purpose)) }
    }

    // MARK: Devices

    public func devices() -> [SyncDevice] {
        guard let keyring else { return [] }
        return keyring.devices.map { entry in
            SyncDevice(entry, state.names[entry.id] ?? keyring.details[entry.id], isThisDevice: entry.id == device,
                       lastSynced: entry.id == device ? state.lastSynced : state.seen[entry.id]?.body.at)
        }.sorted { ($0.isThisDevice ? 0 : 1, $0.addedAt, $0.id) < ($1.isThisDevice ? 0 : 1, $1.addedAt, $1.id) }
    }

    /// The name and kind of a device that made a change (``writer(of:)``), also
    /// of one that was removed or has taken a new ID since. `nil` for one that
    /// the vault never had.
    ///
    /// Any device in the vault can put another's ID in its changes, so this is
    /// for showing, not for deciding what to trust.
    public func writer(_ id: String) -> (name: String, kind: String, isThisDevice: Bool)? {
        let isThisDevice = id == device || id == state.former || state.oldIDs.contains(id)
        if let details = state.names[id] ?? keyring?.details[id] { return (details.name, details.kind, isThisDevice) }
        return isThisDevice ? (details.name, details.kind, true) : nil
    }

    /// Says that a device may stay which others removed
    /// (``SyncReport/heldFor``). This device then sends its edits again. Each
    /// device that asks needs its own answer, because a stolen one could
    /// otherwise answer for all. When someone removes it again, this device
    /// asks again.
    public func trust(_ id: String) throws {
        try main.change { state in
            guard let settled = state.questions.removeValue(forKey: id) else { return }
            state.answered[id, default: []].formUnion(settled)
        }
    }

    /// Ends the dispute after the recovery code was changed on several devices
    /// at once, for the side this device is on. Call it once the devices of the
    /// other sides that the person still has were added here again: what only
    /// the others have is lost then. Throws ``SyncError/notReady`` while there
    /// is another reason for the dispute.
    public func giveUpOtherSides() async throws {
        try await exclusively {
            guard try await run().isKeyringDisputed else { return }
            let ring = try readyKeyring()
            guard !rivals.isEmpty, let keys, ring.isCurrent(device) else { throw SyncError.notReady }
            let settled = rivals
            try await write(ring.child(signer: device, keys: keys, now: now) { payload, _ in payload.settles = settled }, for: nil)
            guard try await !run().isKeyringDisputed else { throw SyncError.notReady }
        }
    }

    /// Removes a device: it reads nothing written afterwards, and nothing it
    /// writes counts. Its edits that this device has read stay. Returns what
    /// syncing before and after brought.
    ///
    /// It's out at once, before the store has this device's next snapshot
    /// safe. Until then, only this device may have the removed one's last
    /// edits.
    ///
    /// The device keeps what it had, and while it can still reach the store,
    /// it can open the blobs that went up before.
    ///
    /// A device that has taken a new ID meanwhile goes with that one.
    ///
    /// When it throws, the device may have been removed all the same: sync and
    /// look at ``devices()``.
    @discardableResult
    public func remove(_ id: String) async throws -> SyncReport {
        try await exclusively {
            guard id != device else { throw SyncError.thisDevice }
            // Read as much as possible of what it wrote before drawing the line.
            let before = try await run()
            let listed = id, id = keyring.map { currentID(of: listed, in: $0) } ?? listed
            guard id != device else { throw SyncError.thisDevice }
            // A device that names keyring versions nobody has holds up
            // everyone. That must not keep it from being removed, also when
            // there are several.
            // One that would start over but holds its edits back can still do
            // this, and so can one that waits for the store to show what the
            // device may have spoiled.
            let isStartingOver = !state.isHolding && !state.isLeftOut && state.replacing != nil && state.rebuild.map { $0.former != nil } != false
            let isWaitingForOthers = !before.waitingFor.isEmpty && !before.waitingFor.contains(id) && !state.heldFor.contains(id)
            guard phase == .on, isStartingOver || (!before.isWaiting || state.isHolding) && !isWaitingForOthers else {
                throw SyncError.notReady
            }
            // Its snapshots may be the only ones with what this device wrote
            // before it went back.
            if let session, state.snapshots.contains(where: { $0.device == id && $0.addsTo(state.applied, except: "") }) {
                var ignored = SyncReport()
                try await readSnapshots(session, into: main, own: true, &ignored)
            }
            if isStartingOver {
                // What it wrote counts only through this device, which sends all
                // it has again anyway. So it needn't read those logs under its
                // new ID. The others send what they had read too.
                if var session {
                    session.removing = id
                    var ignored = SyncReport()
                    try await readLogs(session, into: main, &ignored)
                }
                try await writeKeyring(.remove([id: LastLog(number: 0)]))
                let report = try await run()
                if let keyring, keyring.isCurrent(currentID(of: id, in: keyring)) { throw SyncError.notReady }
                return report
            }
            if var session {
                session.removing = id
                var ignored = SyncReport()
                do { try await readLogs(session, into: main, &ignored) } catch SyncError.replaced {
                    // The store shows only now that this device's database
                    // went back. It starts over with the next sync, or once
                    // it holds nothing back any more.
                    if !state.isHolding {
                        try main.change { $0.mustStartOver = true }
                        throw SyncError.notReady
                    }
                }
            }
            try await coverLogs(of: id)
            try await writeKeyring(.remove([id: lastLog(of: id)]))
            var report = try await run()
            report.rejected.formUnion(before.rejected)
            // It may have taken another ID just then, or been added elsewhere.
            if let keyring, keyring.isCurrent(currentID(of: id, in: keyring)) { throw SyncError.notReady }
            return report
        }
    }

    /// Makes sure that what a device wrote, and the logs its snapshots cover,
    /// are in the snapshot of another one before it's removed. Its own don't
    /// count afterwards.
    private func coverLogs(of id: String) async throws {
        let lastLog = state.applied[id] ?? 0, own = state.snapshots.filter { $0.device == id }
        let isCovered = state.snapshots.contains { other in
            other.device != id && other.covers[id] ?? 0 >= lastLog && !own.contains { $0.addsTo(other.covers, except: "") }
        }
        // While edits are held back, a snapshot would give them away. The one
        // after the removal has the logs then.
        guard !isCovered, !state.isHolding, let session else { return }
        var ignored = SyncReport()
        // What came with part of a snapshot goes out in this device's logs
        // first, so that the new one says where it's from.
        if !state.begun.isEmpty {
            try main.change { state in
                state.begun = []
                try main.sendEverythingAgain()
            }
        }
        // An edit made meanwhile puts the snapshot off.
        for _ in 0..<10 {
            try await writeLogs()
            guard try await writeSnapshot() else { continue }
            try await upload(&ignored)
            return try await finishSnapshot(session, &ignored)
        }
        throw SyncError.notReady
    }

    // MARK: Recovery

    /// Changes the recovery code, which needs the current one. The old code
    /// then opens only what was written before.
    ///
    /// When it throws, the new code may count all the same. Keep both until
    /// it returns: calling it again with the same codes settles it.
    public func changeRecoveryCode(from current: RecoveryCode, to new: RecoveryCode) async throws {
        try await exclusively {
            _ = try await run()
            let keyring = try readyKeyring()
            let old = try current.keys(app: app.id), proof = try new.keys(app: app.id)
            // An earlier call got through.
            if keyring.payload.recovery == proof.publicKeys { return try main.change { $0.isCodeChanged = false } }
            guard keyring.payload.recovery == old.publicKeys else { throw SyncError.wrongCode }
            // Not written again if it loses, because only another use of the
            // code wins over it, and the codes are never stored.
            let next = try keyring.child(signer: Keyring.recoveryID, keys: old, now: now, newKey: SymmetricKey(size: .bits256), proof: proof) { payload, _ in
                payload.recovery = proof.publicKeys
            }
            try await VaultStore(base: store, vault: keyring.vault).create(next.name, next.object)
            try follow(next, after: keyring)
            try main.change { $0.recoverySavedAt = now }
            // The code is changed, whether or not the others can be told now.
            _ = try? await run()
        }
    }

    /// What a recovery code opens.
    private struct Found {
        var vault: VaultStore
        var tree: KeyringTree
        /// The newest version that this code proves.
        var anchor: Keyring.Checked
        /// Every vault key that the code can open.
        var readKeys: [Data: SymmetricKey]
        /// Whether the store has versions that build on one that's missing.
        var isIncomplete: Bool
    }

    /// The object of a version: this device's own copy, or the store's.
    private func versionObject(_ name: String, in vault: VaultStore) async throws -> Data {
        if vault.vault == state.vault, let own = try main.keyrings(vault.vault)[name] { return own }
        return try await vault.get(name)
    }

    /// Whether the store lists versions next to `known` that can't be checked,
    /// because one that they build on, or a signature, is gone or damaged.
    private func missesVersions(_ vault: VaultStore, _ known: [Keyring.Checked]) async throws -> Bool {
        let byID = Dictionary(known.map { ($0.id, $0) }) { first, _ in first }, have = Set(known.map(\.name))
        var others: [Keyring.Checked] = []
        for name in try await vault.list(Keyring.prefix) where !have.contains(name) {
            guard let parsed = Keyring.parse(name) else { continue }
            let object: Data
            do { object = try await vault.get(name) } catch ObjectStoreError.notFound { return true }
            guard let checked = try? Keyring.decode(object), checked.id.hex == parsed.id else { return true }
            guard checked.version == parsed.version, checked.payload.vault == vault.vault, checked.payload.app == app.id else { continue }
            others.append(checked)
        }
        // Signed, but against the rules, and what builds on that.
        var isIgnored: Set<Data> = []
        for version in others.sorted(by: { $0.version < $1.version }) {
            if let parent = byID[version.payload.parent] {
                guard Keyring.isSigned(version, onTopOf: parent) else { return true }
                isIgnored.insert(version.id)
            } else if isIgnored.contains(version.payload.parent) { isIgnored.insert(version.id) } else { return true }
        }
        return false
    }

    /// The vault this code opens.
    private func findVault(_ recovery: PrivateKeys) async throws -> Found {
        var best: (vault: VaultStore, anchor: Keyring.Checked)?
        // This device has all versions of its own vault, whatever the store
        // lost.
        for vault in try await Set(vaults().keys).union([state.vault].compactMap { $0 }).sorted() {
            let scoped = VaultStore(base: store, vault: vault), own = vault == state.vault ? try main.keyrings(vault) : [:]
            let names = try await Set(scoped.list(Keyring.prefix)).union(own.keys).compactMap { name in Keyring.parse(name).map { (name, $0) } }
            // The store can't make up a version this code proves, and through
            // its parent ID it vouches for the ones before.
            for (name, parsed) in names.sorted(by: { ($1.1.version, $0.0) < ($0.1.version, $1.0) }) {
                if let best, best.anchor.version >= parsed.version { break }
                let object: Data
                do { object = try await versionObject(name, in: scoped) } catch ObjectStoreError.notFound { continue }
                guard let checked = try? Keyring.decode(object), checked.id.hex == parsed.id, checked.version == parsed.version,
                      checked.payload.vault == vault, checked.payload.app == app.id, checked.payload.recovery == recovery.publicKeys,
                      let proof = checked.signed.recoveryProof,
                      recovery.publicKeys.verify(proof, over: Keyring.proofMessage(checked.signed.payload)) else { continue }
                best = (scoped, checked)
                break
            }
        }
        guard let best else { throw SyncError.wrongCode }
        let history: [Keyring.Checked]
        do { history = try await self.history(of: best.anchor, in: best.vault) } catch ObjectStoreError.notFound { throw SyncError.keyringIncomplete }
        let versions = try await versions(from: history[history.count - 1], in: best.vault)
        // Something may have been written under a version that lost.
        let readKeys = versions.reduce(into: [:]) { result, version in
            result.merge((try? Keyring.open(version, reader: Keyring.recoveryID, keys: recovery))?.sealer.keys ?? [:]) { first, _ in first }
        }
        return Found(vault: best.vault, tree: KeyringTree(versions, acks: [:]), anchor: best.anchor, readKeys: readKeys,
                     isIncomplete: try await missesVersions(best.vault, versions))
    }

    /// The versions that the vault's devices may follow and where this code
    /// counts: more than one where devices removed each other.
    private func candidates(_ found: Found, _ recovery: PrivateKeys) -> [Keyring.Checked] {
        func isOpen(_ version: Keyring.Checked) -> Bool {
            version.payload.recovery == recovery.publicKeys && found.tree.lineage(of: version.id).contains(found.anchor.id)
        }
        // A device that is in the vault settles it for its own side.
        if state.vault == found.vault.vault, let keyring, case .follow(let mine)? = found.tree.outcome(following: keyring.id), isOpen(mine.version) {
            return [mine.version]
        }
        return found.tree.sides().filter(isOpen)
    }

    /// Where devices of the vault removed each other, what each side has.
    /// Show their devices, and pass the one whose devices the person still has
    /// to ``recover(with:keeping:keepingEdits:side:acceptingLosses:)``.
    public func keyringSides(with code: RecoveryCode) async throws -> [KeyringSide] {
        try await exclusively {
            let recovery = try code.keys(app: app.id), found = try await findVault(recovery)
            let candidates = candidates(found, recovery), common = onEverySide(found, candidates)
            return try candidates.map { version in
                let details = try goingOn(from: version, found, recovery).details
                return KeyringSide(id: version.id.hex, changedAt: version.payload.createdAt, devices: version.payload.devices.map { entry in
                    SyncDevice(entry, details[entry.id], isThisDevice: entry.id == device)
                }, onEverySide: common)
            }
        }
    }

    /// The devices that every side lists. A stolen device can add any others
    /// to its own.
    private func onEverySide(_ found: Found, _ candidates: [Keyring.Checked]) -> Set<String> {
        let sides = (found.tree.sides() + candidates).map { Set($0.payload.devices.map(\.id)) }
        return sides.dropFirst().reduce(sides.first ?? []) { $0.intersection($1) }
    }

    /// The last version on the way to `version` whose format this app knows,
    /// with the keys of the last one that the recovery key opens. A stolen
    /// device may have written some that it can't. What they say about who is
    /// in the vault counts all the same.
    private func goingOn(from version: Keyring.Checked, _ found: Found, _ recovery: PrivateKeys) throws -> Keyring {
        let lineage = found.tree.lineage(of: version.id), possible = found.tree.versions.reversed().filter {
            lineage.contains($0.id) && $0.payload.recovery == recovery.publicKeys && $0.payload.format <= SyncFormat.version
        }
        guard let last = possible.first else { throw SyncError.wrongCode }
        for version in possible {
            if let ring = try? Keyring.open(version, reader: Keyring.recoveryID, keys: recovery) { return ring.adding(readKeys: found.readKeys).goingOn(from: last) }
        }
        throw SyncError.wrongCode
    }

    /// Opens the vault with the recovery code, without another device, and
    /// adds this one. Removes the others, which recovering means are lost,
    /// except those in `keeping`. Also settles it when devices removed each
    /// other, for the side that this device is on.
    ///
    /// What's on this device becomes the vault's. When it was in the vault
    /// before, everything it has stays, too.
    ///
    /// This waits until the store has all of the vault's content safe under
    /// this device's name (``ObjectStore/isStored(_:)``), which takes as long
    /// as uploading it. Cancel the task to stop: the vault is then as before.
    ///
    /// - Parameters:
    ///   - keepingEdits: whether what's on a device from outside the vault
    ///     goes into it.
    ///   - keeping: the devices that stay. Where devices removed each other,
    ///     only those that every side has can (``KeyringSide/onEverySide``).
    ///   - side: which devices to go on with, by ``KeyringSide/id``. Without
    ///     it, this throws ``SyncError/keyringStalemate`` on a device from
    ///     outside the vault when the vault's devices removed each other.
    ///   - acceptingLosses: go on even if the store misses some of what the
    ///     devices wrote. Without it that throws ``SyncError/incomplete``: a
    ///     store that syncs slowly may still show it later, and what a
    ///     removed device wrote can't be read afterwards. Also go on when one
    ///     of the devices says that the vault needs a newer app. When versions
    ///     of the list of devices are missing or damaged, it takes `side`
    ///     instead (``SyncError/keyringIncomplete``).
    @discardableResult
    public func recover(with code: RecoveryCode, keeping: Set<String> = [], keepingEdits: Bool, side: String? = nil,
                        acceptingLosses: Bool = false) async throws -> SyncReport {
        try await exclusively {
            let recovery = try code.keys(app: app.id), found = try await findVault(recovery)
            let candidates = candidates(found, recovery).filter { side == nil || $0.id.hex == side }
            // The code was changed since, or the version that set it lost.
            guard let last = candidates.first else { throw side == nil ? SyncError.wrongCode : SyncError.keyringStalemate }
            guard candidates.count == 1 else { throw SyncError.keyringStalemate }
            // Going on without the versions in between would shut out every
            // device they added and lose what it wrote.
            guard side != nil || !found.isIncomplete else { throw SyncError.keyringIncomplete }
            let common = onEverySide(found, candidates)
            if let odd = keeping.first(where: { !common.contains($0) }) { throw SyncError.notOnEverySide(odd) }
            guard acceptingLosses || last.payload.format <= SyncFormat.version else { throw SyncError.needsNewerApp }
            let wasHere = state.vault == found.vault.vault
            var opened = try goingOn(from: last, found, recovery)
            opened.knownKeys = Set(found.tree.versions.map(\.payload.keyID))
            if wasHere, let keyring { opened = opened.adding(readKeys: keyring.sealer.keys) }
            // Read everything with the recovery key first.
            let (id, keys) = try newIdentity()
            try main.change { $0.hasOfferedID = true }
            let fresh = try freshReplica(id)
            defer { discard(fresh) }
            var report = SyncReport()
            var session = Session(ring: opened, objects: found.vault, versions: Set(found.tree.versions.map(\.id.hex)))
            session.newerVersions = Set(found.tree.versions.filter { $0.payload.format > SyncFormat.version }.map(\.id.hex))
            session.isLastReader = acceptingLosses && keeping.isEmpty
            try await readLogs(session, into: fresh, &report)
            if !acceptingLosses { try await requireAll(in: fresh, session, &report) }

            let joined = try opened.child(signer: Keyring.recoveryID, keys: recovery, now: now, newKey: SymmetricKey(size: .bits256)) { payload, details in
                for old in payload.devices.map(\.id) where !keeping.contains(old) || old == device {
                    let lastLog = fresh.state.applied[old] ?? 0
                    Self.remove(old, lastLog, tag: fresh.state.tag(of: old, lastLog), &payload)
                }
                payload.devices.append(.init(id: id, keys: keys.publicKeys, addedAt: now))
                details[id] = self.details
            }
            try secrets.write(Self.keyName(id), keys.serialize())
            // What the removed devices wrote counts only through a snapshot
            // from now on, so that goes up first.
            let written = try await makeSnapshot(of: fresh, by: id) { name, body in
                try await found.vault.create(name, Self.seal(body, name: name, keys, joined))
            }
            // If this device broke before that is up, the vault would be empty.
            var pause = 0.1
            while let written, try await !isStored(written, found.vault) {
                try await Task.sleep(for: .seconds(pause))
                pause = min(pause * 2, 5)
            }
            try await found.vault.create(joined.name, joined.object)
            try install(fresh, keeping: wasHere || keepingEdits ? isFromOutside(joined.vault) ? .withAllBlobs : .withNewBlobs : .nothing) { state in
                let old = state
                state = SyncState(device: id)
                try main.forgetErased()
                if wasHere { state.oldIDs = old.oldIDs + [old.device] }
                state.leftVaults = old.leftVaults.union(old.vault.map { [$0] } ?? []).subtracting([joined.vault])
                state.vault = joined.vault
                state.keyring = joined.object
                state.keyringSince = now
                state.writing = written
                state.first = found.tree.versions.first?.object
                try remember(found.tree.versions + [joined.checked], &state)
                state.recoverySavedAt = wasHere ? old.recoverySavedAt : found.tree.recoverySince(opened.id)
            }
            self.keys = keys
            keyring = joined
            joinedWith = nil
            return try await run()
        }
    }

    /// Throws `incomplete` unless `fresh` has everything that the vault's
    /// devices wrote, as far as the store shows.
    private func requireAll(in fresh: Replica, _ session: Session, _ report: inout SyncReport) async throws {
        let applied = fresh.state.applied
        let markers = try await markers(session, after: [:], &report)
        let listed = Dictionary(grouping: try await session.objects.list("log/").compactMap(Self.parseLog), by: \.device)
            .compactMapValues { $0.map(\.number).max() }
        // A device writes a marker once it's in, so one without any may have
        // written more that doesn't show yet. One that stopped while it
        // recovered or started over has a snapshot.
        let snapshots = Set(try await indexes(session, known: [], &report).snapshots.map(\.device))
        let areShown = session.ring.devices.allSatisfy { markers[$0.id] != nil || snapshots.contains($0.id) || $0.id == device }
        guard areShown, !report.isWaitingForKeyring,
              (markers.values.map(\.body.applied) + [session.lastLogs, listed]).allSatisfy({ session.reaches(applied, $0) }) else {
            throw SyncError.incomplete
        }
    }

    /// Whether what's on this device hasn't been in that vault.
    func isFromOutside(_ vault: String) -> Bool {
        state.vault != vault || state.rebuild.map { $0.former == nil } == true
    }
}
