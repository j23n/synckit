import Automerge
import Crypto
import Foundation

/// Keeps an app's entities in step on a person's devices, through a store
/// that can't read anything (docs/FORMAT.md).
///
/// Every entity is an Automerge document that the app reads and edits here,
/// with or without a vault and with or without a connection. ``sync()`` sends
/// this device's edits, sealed and signed, and applies the other devices'.
/// Large files are blobs, which go up and down on their own
/// (``uploadBlobs()``, ``download(_:)``).
///
/// Every step is saved in one transaction with what it did, so the app can be
/// stopped anywhere. Only one process may open a folder at a time.
public actor SyncEngine {
    public enum Phase: Sendable, Equatable {
        /// Not in a vault: set one up, join one, or recover one. Entities
        /// can be edited, and stay on this device.
        case off
        /// In a vault, but still reading what the device that added this one
        /// had. Entities can't be edited yet.
        case catchingUp
        case on
        /// Removed on another device. The entities are still here. Joining
        /// again makes it a new device.
        case removed
    }

    static let logBytes = 1_000_000
    static let partBytes = 4_000_000
    static let logsBeforeSnapshot = 64
    static let snapshotAge: TimeInterval = 30 * 86400
    /// How long to wait after a snapshot before writing another only to
    /// leave out what was erased.
    static let erasingPause: TimeInterval = 86400
    /// How long the logs of a removed device that don't count, and the blobs
    /// only they refer to, stay in the store: it may have taken a new ID and
    /// still be looking for them.
    static let leftoverAge: TimeInterval = 30 * 86400
    /// How long the store may take to show something before this device stops
    /// waiting for it.
    static let patience: TimeInterval = 86400
    /// How long the store may not show a keyring version before this device
    /// puts it back, and how often it reads them all to see if they're whole.
    static let putBackAfter: TimeInterval = 3600
    static let keyringCheckedEvery: TimeInterval = 7 * 86400
    /// How often a device reads its own snapshot back.
    static let snapshotCheckedEvery: TimeInterval = 7 * 86400
    /// How often a device looks whether the store has all its blobs.
    static let blobsCheckedEvery: TimeInterval = 7 * 86400
    /// After this, a device writes a read marker though nothing is new, so
    /// that it doesn't count as quiet.
    static let markerAge: TimeInterval = 7 * 86400
    /// How long a device that starts over waits for what the store may have
    /// lost.
    static let startsOverAfter: TimeInterval = 7 * 86400
    /// After this long without a read marker, a device shows as quiet.
    static let quietAfter: TimeInterval = 14 * 86400

    package let app: SyncApp
    let folder: URL
    /// The whole store: every vault, and the pairing messages.
    let store: any ObjectStore
    let secrets: any SecretStore
    let details: Keyring.Details
    let usesEnclave: Bool
    let clock: @Sendable () -> Date

    let main: Replica
    /// The actor of the edits made since the app started. Never one from
    /// before, because the database may be a backup's: a change's actor and
    /// number name it, so no two different changes may share them.
    var actor: ActorId
    /// This device's keys, or those of the ID it's joining with.
    var keys: PrivateKeys?
    var keyring: Keyring?
    /// The versions that changed the recovery code on other sides, while that
    /// isn't settled.
    var rivals: [Data] = []
    /// The versions on the way to the one followed that others don't follow,
    /// because devices removed each other.
    var contested: [Keyring.Checked] = []
    /// By device of the version followed, the IDs it had before.
    var formerIDs: [String: Set<String>] = [:]
    /// Whether whatever this device signs in the keyring is void for the
    /// others, because one that isn't in the vault any more removed it.
    var isVoided = false
    /// The keyring versions this device wrote since it last read them all.
    var justWritten: [Keyring.Checked] = []
    /// Keyring versions already decoded, by stored name. A version's name is
    /// the hash of its payload, so it never changes.
    var keyringCache: [String: Keyring.Checked] = [:]
    /// The new device's side of pairing, while it lasts.
    var joining: Joining?
    /// The code this device joined with, for a call that was still going on.
    var joinedWith: PairingCode?
    /// The offering device's side of pairing, by place.
    var offers: [String: Offering] = [:]
    /// The places of codes that count no more, whatever the store still has.
    var voidPlaces: Set<String> = []

    /// The sync that hasn't begun yet, which every call joins.
    private var upcoming: UUID?
    /// The syncs that someone waits for.
    private var runs: [UUID: Run] = [:]
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// The blobs that are going up now, which aren't collected meanwhile.
    var uploading: Set<BlobReference> = []
    var isUploading = false
    var downloads: [BlobReference: Download] = [:]
    /// The files that are being attached and that no entity refers to yet.
    var attaching: Set<String> = []

    private struct Run {
        var task: Task<SyncReport, any Error>
        var waiting = 0
        var cancelled = 0
    }

    struct Download {
        var id = UUID()
        var task: Task<Void, any Error>
        var waiting = 0
        var isCancelled = false
    }

    struct Joining: Sendable {
        var code: PairingCode
        var keepingEdits: Bool
        var startedAt: Date
        var id: String
        var keys: PrivateKeys
        var request: Data
        var offer: Data?
        var hasSentRequest = false
        var isConfirmed = false
        /// The commitment's bytes, and whether they're in the store.
        var commit: Data
        var hasSentCommit = false
    }

    struct Offering: Sendable {
        var commit: Data
        var offer: Data
        /// The ID of the keyring version it names.
        var keyring: Data
        var isSent = false
        /// The device the person approved.
        var approved: String?
    }

    /// A new Automerge actor, whose first 16 bytes are the device's ID, so
    /// that every change says which device made it (``writer(of:)``). The rest
    /// is random, because two different changes may never have the same actor
    /// and number.
    static func newActor(_ device: String) -> ActorId {
        guard let uuid = UUID(uuidString: device) else { return ActorId() }
        let random = UUID()
        return withUnsafeBytes(of: uuid.uuid) { id in withUnsafeBytes(of: random.uuid) { ActorId(data: Data(id) + Data($0)) ?? ActorId() } }
    }

    /// The ID of the device that made a change, from the change's actor.
    /// ``device(_:)`` has its name. `nil` for the changes that every device
    /// makes the same (``SyncApp``).
    public static func writer(of actor: ActorId) -> String? {
        guard let bytes = Data(hex: actor.description), bytes.count == 32 else { return nil }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)).uuidString.lowercased() }
    }

    var state: SyncState { main.state }
    var device: String { main.state.device }
    var now: Date { clock() }

    /// - Parameters:
    ///   - folder: where SyncKit keeps this device's copy, encrypted. Not in a
    ///     synced folder or an App Group's; it's kept out of backups. Only one
    ///     engine can have it open.
    ///   - store: where the sealed objects go.
    ///   - secrets: the Keychain in an app. It must throw while it's locked:
    ///     when it says that there are no keys, this device gives up its place
    ///     in the vault. Without the key to the folder this throws
    ///     ``SyncError/unreadableCopy``.
    ///   - deviceName, deviceKind: how the person's other devices list this
    ///     one, such as `mac`, `iphone` or `ipad`.
    ///   - usesEnclave: whether signing keys are made in the Secure Enclave
    ///     where there is one.
    public init(app: SyncApp, folder: URL, store: any ObjectStore, secrets: any SecretStore, deviceName: String, deviceKind: String,
                usesEnclave: Bool = true, clock: @escaping @Sendable () -> Date = { Date() }) throws {
        self.app = app
        self.folder = folder
        self.store = store
        self.secrets = secrets
        self.details = .init(name: deviceName, kind: deviceKind)
        self.usesEnclave = usesEnclave
        self.clock = clock
        try Self.prepare(folder)
        main = try Replica(url: folder.appendingPathComponent("sync.sqlite")) { try LocalKey.load(from: secrets, isNew: $0) }
        // Left by a stop while everything was read again.
        Replica.remove(at: Self.rebuildFile(folder))
        if main.state.vault == nil, !main.state.hasOfferedID, try secrets.read(Self.keyName(main.state.device)) == nil {
            // Its edits say who made them from the start, so it gets the ID
            // that goes with its keys before the first one.
            let keys = try PrivateKeys.generate(enclave: usesEnclave), id = keys.publicKeys.deviceID
            try secrets.write(Self.keyName(id), keys.serialize())
            try main.change { $0.device = id }
        }
        actor = Self.newActor(main.state.device)
        if let object = main.state.keyring {
            keys = try secrets.read(Self.keyName(main.state.device)).map { try PrivateKeys(serialized: $0) }
            keyring = try Self.open(Keyring.decode(object), for: main.state, secrets)?.adding(readKeys: Self.readKeys(main, secrets))
            if keyring == nil {
                // The folder went back to before this device took a new ID,
                // and the old one's keys are gone: keep the entities, and join
                // again as a new device.
                try main.change { state in
                    let old = state
                    state = SyncState()
                    state.vault = old.vault
                    state.former = old.device
                    state.applied = old.applied.filter { $0.key != old.device }
                    state.tags = old.tags.filter { $0.key != old.device }
                }
            }
        }
        try Self.freeWhatIsGone(main, in: folder)
        Self.sweepBlobs(folder: folder, main, besides: [])
    }

    /// Lets go of the folder, so that another engine can open it. Don't use
    /// this one afterwards.
    public func close() { main.close() }

    private static func prepare(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        #if canImport(Darwin)
        // A device restored from a backup has no state and joins again,
        // instead of using log numbers twice.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = folder
        try folder.setResourceValues(values)
        #if !os(macOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: folder.path)
        #endif
        #endif
    }

    public var phase: Phase {
        if state.removed { return .removed }
        if state.keyring == nil { return .off }
        return state.catchUp == nil ? .on : .catchingUp
    }

    public var lastSynced: Date? { state.lastSynced }
    /// When the recovery code in use was made.
    public var recoveryCodeSavedAt: Date? { state.recoverySavedAt }

    // MARK: One at a time

    /// Runs `body` once nothing else that talks to the store about keyrings,
    /// logs and snapshots is running. Edits and blobs don't wait for it.
    func exclusively<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        if isBusy { await withCheckedContinuation { waiting.append($0) } } else { isBusy = true }
        defer {
            // Hands over directly, so nobody slips in between.
            if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
        }
        return try await body()
    }

    /// Sends and fetches everything new but blobs. Calls made while one is
    /// running share the next one, because the running one may be past what
    /// they're about. It stops, between two steps, once everyone who waits for
    /// it is cancelled.
    @discardableResult
    public func sync() async throws -> SyncReport {
        let id = upcoming ?? UUID()
        upcoming = id
        let task = runs[id]?.task ?? Task {
            try await exclusively {
                if upcoming == id { upcoming = nil }
                return try await run()
            }
        }
        runs[id, default: Run(task: task)].waiting += 1
        defer { leave(id) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { Task { await cancel(id) } }
    }

    /// Someone who waited for a sync was cancelled.
    private func cancel(_ id: UUID) {
        runs[id]?.cancelled += 1
        guard let run = runs[id], run.cancelled >= run.waiting else { return }
        run.task.cancel()
        // Whoever comes next starts another.
        if upcoming == id { upcoming = nil }
    }

    private func leave(_ id: UUID) {
        if upcoming == id { upcoming = nil }
        runs[id] = nil
    }

    /// One sync (docs/FORMAT.md, "Syncing"). When it finds something else
    /// under a name this device was about to write, or a trace of a log it
    /// doesn't remember, this device starts over and goes on.
    func run() async throws -> SyncReport {
        var report: SyncReport?
        for _ in 0..<3 where report == nil {
            do { report = try await runOnce() } catch SyncError.replaced { try main.change { $0.mustStartOver = true } }
        }
        var result: SyncReport
        if let report { result = report } else { result = try await runOnce() }
        try fill(&result)
        return result
    }

    private func runOnce() async throws -> SyncReport {
        try Task.checkCancellation()
        guard state.keyring != nil else { throw SyncError.notSetUp }
        var report = SyncReport()
        if state.removed {
            // The device that removed this one may have been out itself, which
            // the store shows only now.
            do { try await readKeyring(&report) } catch let error as CancellationError { throw error } catch { throw SyncError.removed }
            try main.change { state in
                state.removed = false
                // The others may have taken its blobs for leftovers.
                try upload { $0.writer == device }
            }
            report = SyncReport()
        }
        if state.mustCreateVault, let vault = state.vault, let first = state.first, let name = try? Keyring.decode(first).name {
            do { try await VaultStore(base: store, vault: vault).create(name, first) } catch ObjectStoreError.alreadyExists {}
            try main.change { $0.mustCreateVault = false }
        }
        try await readKeyring(&report)
        guard !report.isLeftOut else {
            report.isWaiting = true
            return report
        }
        try await readMarkers(&report)
        try await readSnapshotIndexes(&report)
        try await startOverIfNeeded(&report)
        guard !report.isWaiting else { return report }
        if state.rebuild != nil {
            try await rebuild(&report)
            // Until that is done, nothing goes into what it replaces.
            guard state.rebuild == nil else {
                report.isWaiting = true
                return report
            }
        }
        guard let session else { throw SyncError.notSetUp }
        guard session.ring.isCurrent(device) else {
            report.isWaiting = true
            return report
        }
        try await readLogs(session, into: main, &report)
        try await noteWhereStuck(session, &report)
        try sendSurplus(session)
        try await readLostLogs(session, &report)
        if let catchUp = state.catchUp, session.reaches(state.applied, catchUp) {
            try main.change { $0.catchUp = nil }
        }
        guard !report.isWaitingForKeyring, state.catchUp == nil else {
            // What it needs may be damaged in the store. The others have it.
            if state.catchUp != nil, state.rebuild == nil {
                try writeMarker()
                try await upload(&report)
            }
            return report
        }
        try acknowledge()
        if !state.isHolding { try await writeLogs() }
        try writeMarker()
        try await upload(&report)
        try await cleanUp(&report)
        try await lookForOtherVaults(&report)
        try main.change { $0.lastSynced = now }
        return report
    }

    // MARK: Reading and writing objects

    /// What it takes to read a vault's objects: the keyring version followed
    /// and the objects named under its vault.
    struct Session {
        var ring: Keyring
        var objects: any ObjectStore
        /// The IDs of the keyring versions an object may name.
        var versions: Set<String>
        /// Those of them whose format this app doesn't know.
        var newerVersions: Set<String> = []
        /// This device's old ID and the last of its logs that counts, while
        /// it reads its own from before it started over.
        var former: SyncState.Replacing?
        /// A device that is about to be removed. What builds on logs that
        /// don't count is left out of its logs, so that the rest isn't lost
        /// with it. Who has those logs sends it again.
        var removing: String?
        /// Whether nobody else will read the logs after this device, so that
        /// whatever can't be read is left out.
        var isLastReader = false

        /// Whether `applied` reaches as far as `expected`, as far as those
        /// logs count.
        func reaches(_ applied: [String: Int], _ expected: [String: Int]) -> Bool {
            let lastLogs = lastLogs
            return expected.allSatisfy { writer, number in
                (!ring.isCurrent(writer) && lastLogs[writer] == nil) || applied[writer] ?? 0 >= min(number, lastLogs[writer] ?? number)
            }
        }

        /// The last log that counts, of each removed device.
        var lastLogs: [String: Int] { Dictionary(ring.removed.map { ($0.id, $0.lastLog) }) { first, _ in first } }

        /// The tags of those logs, where they're known.
        var lastTags: [String: Data] { Dictionary(ring.removed.compactMap { gone in gone.tag.map { (gone.id, $0) } }) { first, _ in first } }

        /// `read` without the logs that don't count: those of a removed
        /// device past its last one, or of a device whose addition lost.
        ///
        /// - Parameter tags: of the last log read of each device. Whoever read
        ///   more than counts of a removed device, or another log under the
        ///   last number, may lack the one that counts.
        func counted(_ read: [String: Int], _ tags: [String: Data]? = nil) -> [String: Int] {
            let lastLogs = lastLogs, lastTags = lastTags
            return read.reduce(into: [:]) { result, entry in
                if ring.isCurrent(entry.key) { result[entry.key] = entry.value } else if let last = lastLogs[entry.key] {
                    result[entry.key] = min(entry.value, last)
                    guard last > 0, let tags, let right = lastTags[entry.key] else { return }
                    let isOther = entry.value > last || (entry.value == last && tags[entry.key].map { $0 != right } == true)
                    if isOther { result[entry.key] = last - 1 }
                }
            }
        }

        /// The keys to check what `writer` signed with, if it counts.
        func keys(of writer: String) -> PublicKeys? {
            if let current = ring.keys(of: writer) { return current }
            return writer == former?.id ? ring.removed.first { $0.id == writer }?.keys : nil
        }
    }

    var session: Session? {
        guard let keyring, let vault = state.vault else { return nil }
        return Session(ring: keyring, objects: VaultStore(base: store, vault: vault), versions: state.versions.union([keyring.id.hex]),
                       newerVersions: state.newerVersions,
                       former: state.rebuild?.former)
    }

    /// Encodes and compresses a value, for the outbox.
    func body(_ value: some Encodable) throws -> Data { try Wire.compress(Wire.encode(value)) }

    func seal(_ body: Data, name: String) throws -> Data {
        guard let keyring, let keys else { throw SyncError.notSetUp }
        return try Self.seal(body, name: name, keys, keyring)
    }

    static func seal(_ body: Data, name: String, _ keys: PrivateKeys, _ ring: Keyring) throws -> Data {
        try SignedObject.sign(ring.sealer.seal(Wire.encode(Envelope(keyring: ring.id, body: body)), name: name), name: name, vault: ring.vault, keys: keys)
    }

    /// Checks that `writer`, a device that counts, signed an object, and
    /// returns what it signed.
    func openSignature(_ name: String, by writer: String, _ session: Session) async throws -> Data {
        guard let signer = session.keys(of: writer) else { throw SyncError.untrusted(name) }
        return try await SignedObject.open(session.objects.get(name), name: name, vault: session.ring.vault, signer: signer)
    }

    /// Opens an object's envelope, once its signatures hold. So whoever isn't
    /// in the vault can't make a device wait for a key that doesn't exist.
    func openEnvelope(_ name: String, by writer: String, _ session: Session) async throws -> Envelope {
        let plain = try await session.ring.sealer.open(openSignature(name, by: writer, session), name: name)
        guard let envelope = try? Wire.decode(Envelope.self, from: plain) else { throw SyncError.damaged(name) }
        guard session.versions.contains(envelope.keyring.hex) else { throw SyncError.unknownKeyring(name) }
        // Its body follows other rules, also when that version lost.
        guard !session.newerVersions.contains(envelope.keyring.hex) else { throw SyncError.needsNewerApp }
        return envelope
    }

    func open<T: Decodable>(_ type: T.Type, _ name: String, by writer: String, _ session: Session) async throws -> T {
        let envelope = try await openEnvelope(name, by: writer, session)
        guard let value = try? Wire.decode(type, from: Wire.decompress(envelope.body)), (value as? any Checkable)?.isSound != false else {
            throw SyncError.damaged(name)
        }
        return value
    }

    /// Files a problem with an object in the report. Returns `false` for an
    /// error that isn't about the object, such as no connection.
    func note(_ error: any Error, _ name: String, _ report: inout SyncReport) -> Bool {
        switch error {
        case ObjectStoreError.notFound: return true
        case ObjectStoreError.unavailable: report.unavailable.insert(name)
        // Sealed on another side, where devices removed each other. Nobody
        // there gives this device the key, so there's nothing to wait for.
        case SyncError.unknownKeyring(let key) where state.isDisputed && keyring?.knownKeys.contains(where: { $0.hex == key }) == true: break
        case SyncError.unknownKeyring: report.waitingFor.insert(name.split(separator: "/").dropFirst().first.map(String.init) ?? name)
        case SyncError.needsNewerApp: report.needsNewerApp = true
        case is SyncError: report.rejected.insert(name)
        default: return false
        }
        return true
    }

    /// Sends the outbox in order. Each body is signed and sealed only now,
    /// with the keyring version this device follows now.
    func upload(_ report: inout SyncReport) async throws {
        var cleared: Set<String> = []
        while let (name, body) = try main.nextOutgoing(besides: state.isHolding ? ["log/", "snap/"] : []) {
            try Task.checkCancellation()
            guard let session else { throw SyncError.notSetUp }
            do { try await session.objects.create(name, seal(body, name: name)) } catch ObjectStoreError.alreadyExists {
                // Sent just before the app stopped, if it's this device's
                // with the same body. With another body, its database went
                // back.
                do {
                    guard try await openEnvelope(name, by: device, session).body == body else { throw SyncError.replaced(name) }
                } catch SyncError.damaged, SyncError.untrusted {
                    // Junk that someone else put there, which nobody can read.
                    guard cleared.insert(name).inserted else { throw SyncError.damaged(name) }
                    try await session.objects.delete(name)
                    continue
                } catch SyncError.unknownKeyring { throw SyncError.replaced(name) }
            }
            try main.change { _ in try main.sent(name) }
            report.uploaded += 1
        }
    }
}
