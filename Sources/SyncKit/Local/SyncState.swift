import Foundation

/// What sync remembers between runs besides the entities. Small, and saved
/// whole in the same transaction as what it describes.
struct SyncState: Codable, Sendable, Equatable {
    /// This device's ID.
    var device: String

    // The vault and its keyring.

    /// The vault this device is in, or was in when there is no `keyring`.
    var vault: String?
    /// The ID this copy had in the vault, when that ID's keys are gone. Its
    /// edits since are another ID's.
    var former: String?
    /// Whether this device has asked to join a vault under its ID.
    var hasOfferedID = false
    /// The IDs this device had in the same vault before it joined again or
    /// recovered it. Their keys may open versions that nobody else can.
    var oldIDs: [String] = []
    /// The keyring version this device follows.
    var keyring: Data?
    /// When this device began to follow it.
    var keyringSince: Date?
    /// Since when the store hasn't shown some version of the keyring.
    var keyringMissingSince: Date?
    /// When this device last read all versions in the store, to see whether
    /// they're whole.
    var keyringCheckedAt: Date?
    /// Devices in the vault that someone removed in a version that isn't
    /// followed, each with what the person's answer would settle
    /// (``KeyringTree/Choice/questions(for:answered:)``). This one sends
    /// nothing meanwhile.
    var questions: [String: Set<String>] = [:]
    var heldFor: Set<String> { Set(questions.keys) }
    /// Whether a device that was removed elsewhere, and that the version
    /// followed doesn't list, has its vault key.
    var mustChangeKey = false
    /// Whether this device sends nothing for now that others could read.
    var isHolding: Bool { !questions.isEmpty || mustChangeKey }
    /// By device, what the person's word that it may stay has settled.
    var answered: [String: Set<String>] = [:]
    /// The name under which this device first saw each device. A stolen one
    /// could give itself another's later.
    var names: [String: Keyring.Details] = [:]
    /// Whether devices removed each other and the recovery code hasn't
    /// settled it. Nothing is deleted meanwhile, because the other side may
    /// win.
    var isDisputed = false
    /// The IDs (hex) of every valid version this device has seen, also those
    /// that lost and those from before it was added. Objects may name them.
    var versions: Set<String> = []
    /// Those of them whose format this app doesn't know.
    var newerVersions: Set<String> = []
    /// Every device that any of those versions lists.
    var everyDevice: Set<String> = []
    /// Whether the version followed lacks this device, which waits to be added
    /// again.
    var isLeftOut = false
    /// Acknowledgments that opened and verified: by device, the version IDs
    /// (hex) it follows or followed.
    var acks: [String: Set<String>] = [:]
    /// The vault's version 1.
    var first: Data?
    /// When this device set up the vault.
    var setUpAt: Date?
    /// The vaults that this device was in before it set up this one. They
    /// weren't set up at the same time.
    var leftVaults: Set<String> = []
    /// Whether version 1 may not be in the store yet.
    var mustCreateVault = false
    /// Another device changed the recovery code, and the app hasn't handled
    /// that yet.
    var isCodeChanged = false
    /// Entities that came back after they were deleted, until the person says
    /// whether to keep them. `nil` for none.
    var returned: Set<EntityID>?
    /// The keyring changes this device wrote, each kept until its
    /// version can't lose any more.
    var pending: [PendingRecord] = []
    /// Whether the keyring's newest version removes this device. That may
    /// turn out not to count.
    var removed = false
    var recoverySavedAt: Date?

    // How far this device has read.

    /// How far each device's log has been applied, its own included.
    var applied: [String: Int] = [:]
    /// The tags (``LogTag``) of the last of those logs, joined, as far back as
    /// they're known without a gap.
    var tags: [String: Data] = [:]
    /// The devices that wrote two logs under one number, of which this one
    /// had read the other. It has sent everything again since.
    var sentAgainFor: Set<String> = []
    /// The latest read marker of each other device.
    var seen: [String: SeenRecord] = [:]
    /// The devices whose next log this device can't get past, though they
    /// wrote more.
    var stuck: [String: StuckRecord] = [:]
    /// Blobs that the store didn't have whole, by reference, and since when.
    /// Some may have come since.
    var lacking: [String: Date] = [:]
    /// By device, its last marker whose missing blobs this one has dealt with.
    var resent: [String: Int] = [:]
    /// When this device last read its own snapshot back.
    var snapshotCheckedAt: Date?
    /// Since when logs that the newest snapshot doesn't cover are gone.
    var gapSince: Date?
    /// When this device last looked whether the store has all blobs, and since
    /// when some are missing.
    var blobsCheckedAt: Date?
    var blobsMissingSince: Date?
    var seenNumber = 0
    var lastSeen: SeenBody?
    /// The complete snapshots of current devices.
    var snapshots: [SnapshotInfo] = []
    /// Snapshots of which only some parts were applied.
    var begun: [SnapshotInfo] = []
    var lastSynced: Date?

    // Work that must go on after a stop.

    /// A snapshot that is going up, to read back before older ones go.
    var writing: SnapshotInfo?
    /// Whether others wait for a snapshot of this device.
    var mustWriteSnapshot = false
    /// How far this device must read before it may edit: what the device
    /// that added it had read.
    var catchUp: [String: Int]?
    /// Whether the store holds something else under a name this device was
    /// about to write, so its database went back.
    var mustStartOver = false
    /// The new ID this device takes because its database went back.
    var replacing: Replacing?
    /// Set when the entities must be read again from the store, keeping some
    /// of what's here.
    var rebuild: Rebuild?
    /// The IDs this device had before. Logs it wrote under them that don't
    /// count may hold edits nobody else has.
    var formers: [Former] = []
    /// Devices that are out of the keyring and whose leftover blobs are gone
    /// from the store.
    var swept: Set<String> = []

    init(device: String = UUID().uuidString.lowercased()) { self.device = device }

    /// The state of a device that is no longer in its vault but keeps the
    /// entities. It knows what it had read, so that when it joins the same
    /// vault again, what it hadn't sent goes along.
    func outside() -> SyncState {
        var state = SyncState()
        state.vault = vault
        state.former = device
        state.applied = applied.filter { $0.key != device }
        state.tags = tags.filter { $0.key != device }
        return state
    }

    struct StuckRecord: Codable, Sendable, Equatable {
        /// The log it needs.
        var number: Int
        var since: Date
    }

    struct SeenRecord: Codable, Sendable, Equatable {
        var number: Int
        var body: SeenBody
        /// By this device's clock.
        var foundAt: Date
    }

    struct Replacing: Codable, Sendable, Equatable {
        var id: String
        /// The last of its own logs that everyone can read.
        var lastLog: Int
        /// The tag of that log, where it's known.
        var tag: Data?
        /// Whether devices have read different logs under one of its numbers.
        /// Then the version that replaces it counts none of its logs, and
        /// each device sends all it has again.
        var hasTwoHistories = false
        /// The snapshot under the new ID, once it's written.
        var snapshot: SnapshotInfo?
        /// When it began.
        var since: Date?
    }

    struct Rebuild: Codable, Sendable, Equatable {
        /// The ID this device had in the same vault, and the last of its logs
        /// that counts. Only edits that hadn't gone out by then are kept.
        /// Without it, this device comes from outside the vault, and
        /// everything it holds is kept.
        var former: Replacing?
        /// Since when the store lacks something this device waits for.
        var since: Date?
        /// The last read marker under the new ID, and what it says is missing.
        var seenNumber = 0
        var missing: [String: Int] = [:]
    }

    /// An ID this device had before its database went back.
    struct Former: Codable, Sendable, Equatable {
        var id: String
        var lastLog: Int
        /// The operations read so far, by log name and place.
        var done: Set<String> = []
        var since: Date
    }

    struct SnapshotInfo: Codable, Sendable, Equatable {
        var device: String
        var random: String
        /// How far it had read each device's logs, as its index says.
        var read: [String: Int]
        var tags: [String: Data]
        /// The same without logs that don't count, under the keyring version
        /// this device followed when it last looked.
        var covers: [String: Int]
        var parts: Int
        /// When this device first saw it.
        var at: Date

        var name: String { "snap/\(device)/\(random)" }
        var index: String { name + "/index" }
        func part(_ number: Int) -> String { "\(name)/\(number)" }
        var total: Int { covers.values.reduce(0) { $0.addingReportingOverflow($1).partialValue } }

        /// Whether it has anything `applied` doesn't.
        func addsTo(_ applied: [String: Int], except device: String) -> Bool {
            covers.contains { $0.key != device && $0.value > applied[$0.key] ?? 0 }
        }

        /// The newest first: the most covered, then the lowest name.
        static func isNewer(_ a: SnapshotInfo, _ b: SnapshotInfo) -> Bool { (b.total, a.name) < (a.total, b.name) }
    }

    /// Notes that this device has read a log, or written one.
    mutating func apply(_ writer: String, _ number: Int, _ tag: Data?) {
        let earlier = number == (applied[writer] ?? 0) + 1 ? tags[writer] ?? Data() : Data()
        applied[writer] = number
        tags[writer] = tag.map { Data((earlier + $0).suffix((writer == device ? Self.mostOwnTags : Self.mostTags) * LogTag.size)) }
    }

    /// Notes that what this device read of a removed one after log `number`
    /// doesn't count.
    mutating func goBack(_ writer: String, to number: Int) {
        let known = (tags[writer]?.count ?? 0) / LogTag.size - ((applied[writer] ?? 0) - number)
        applied[writer] = number
        tags[writer] = known > 0 ? tags[writer].map { Data($0.prefix(known * LogTag.size)) } : nil
    }

    /// How many tags of a device's logs this one keeps, and of its own.
    static let mostTags = 64, mostOwnTags = 1000

    /// The tag of a log that this device has read or written, unless it's from
    /// long ago.
    func tag(of writer: String, _ number: Int) -> Data? {
        guard let tags = tags[writer], let last = applied[writer], number <= last else { return nil }
        let place = tags.count / LogTag.size - 1 - (last - number)
        return place >= 0 ? Data(tags.dropFirst(place * LogTag.size).prefix(LogTag.size)) : nil
    }

    /// The tag of the last log of each device, as snapshots and markers say it.
    var lastTags: [String: Data] { tags.mapValues { Data($0.suffix(LogTag.size)) } }

    var newestSnapshot: SnapshotInfo? { snapshots.min(by: SnapshotInfo.isNewer) }
}

/// A keyring change this device wrote, to write again on top of the winner
/// if another version with the same number wins.
enum PendingChange: Codable, Sendable, Equatable {
    case add(Keyring.Device, Keyring.Details)
    /// Devices to remove, each with the last of its logs that this device
    /// had read.
    case remove([String: LastLog])
    /// This device's old ID replaced by a new one, after its database went
    /// back. Signed with the old ID's keys.
    case replace(old: String, lastLog: LastLog, new: Keyring.Device)

    var isReplacement: Bool { if case .replace = self { true } else { false } }

    var needsNewKey: Bool {
        switch self {
        case .add: false
        case .remove, .replace: true
        }
    }
}

/// The last log of a removed device that counts.
struct LastLog: Codable, Sendable, Equatable {
    var number: Int
    /// Its tag (``LogTag``), where it's known.
    var tag: Data?
}

/// A keyring change this device wrote, and the name of the version it wrote.
struct PendingRecord: Codable, Sendable, Equatable {
    var change: PendingChange
    var name: String
    /// Set until the store has said that it took the version. One that never
    /// shows up isn't written again: whoever made the change was told that it
    /// failed.
    var isUncertain = false
    var since: Date
}
