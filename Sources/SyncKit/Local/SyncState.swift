import Foundation

/// What sync remembers between runs besides the entities. Small, and saved
/// whole in the same transaction as what it describes.
struct SyncState: Codable, Sendable {
    /// This device's ID.
    var device: String

    // The vault and its keyring.

    /// The vault this device is in, or was in when there is no `keyring`.
    var vault: String?
    /// The ID this copy had in the vault, when it came to a device without
    /// that ID's keys. Its edits since are another ID's.
    var former: String?
    /// The keyring version this device follows.
    var keyring: Data?
    /// The versions this device could open: their vault keys are kept for
    /// reading, because something may have been written under one that lost.
    var readKeyrings: [Data] = []
    /// The IDs (hex) of every valid version this device has seen, also those
    /// that lost and those from before it was added. Objects may name them.
    var versions: Set<String> = []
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
    /// The keyring changes this device wrote, each kept until its
    /// version can't lose any more.
    var pending: [PendingRecord] = []
    var removed = false
    var recoverySavedAt: Date?

    // How far this device has read.

    /// How far each device's log has been applied, its own included.
    var applied: [String: Int] = [:]
    /// The latest read marker of each other device.
    var seen: [String: SeenRecord] = [:]
    var seenNumber = 0
    var lastSeen: SeenBody?
    /// The complete snapshots of current devices.
    var snapshots: [SnapshotInfo] = []
    var lastSynced: Date?

    // Work that must go on after a stop.

    /// A snapshot that is going up, to read back before older ones go.
    var writing: SnapshotInfo?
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
    /// Whether entities were erased since this device last wrote a snapshot.
    var erased = false
    /// Devices that are out of the keyring and whose leftover blobs are gone
    /// from the store.
    var swept: Set<String> = []

    init(device: String = UUID().uuidString.lowercased()) { self.device = device }

    struct SeenRecord: Codable, Sendable {
        var number: Int
        var body: SeenBody
    }

    struct Replacing: Codable, Sendable {
        var id: String
        /// The last of its own logs that everyone can read.
        var lastLog: Int
    }

    struct Rebuild: Codable, Sendable {
        /// The ID this device had in the same vault, and the last of its logs
        /// that counts. Only edits that hadn't gone out by then are kept.
        /// Without it, this device comes from outside the vault, and
        /// everything it holds is kept.
        var former: Replacing?
    }

    /// An ID this device had before its database went back.
    struct Former: Codable, Sendable {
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
        /// The same without logs that don't count, under the keyring version
        /// this device followed when it last looked.
        var covers: [String: Int]
        var parts: Int
        /// When this device first saw it.
        var at: Date
        var dropped: [String]

        var name: String { "snap/\(device)/\(random)" }
        var index: String { name + "/index" }
        func part(_ number: Int) -> String { "\(name)/\(number)" }
        var total: Int { covers.values.reduce(0, +) }

        /// Whether it has anything `applied` doesn't.
        func addsTo(_ applied: [String: Int], except device: String) -> Bool {
            covers.contains { $0.key != device && $0.value > applied[$0.key] ?? 0 }
        }

        /// The newest first: the most covered, then the lowest name.
        static func isNewer(_ a: SnapshotInfo, _ b: SnapshotInfo) -> Bool { (b.total, a.name) < (a.total, b.name) }
    }

    var newestSnapshot: SnapshotInfo? { snapshots.min(by: SnapshotInfo.isNewer) }
}

/// An operation from a log that was applied without it, because it builds on
/// edits of a device whose addition lost. If that device is added again, its
/// logs count after all, and the operation is applied once they're read.
struct WaitingOperation: Codable, Sendable {
    var writer: String
    /// How far the operation's writer had read the logs that don't count.
    var after: [String: Int]
    var operation: Operation
}

/// A keyring change this device wrote, to write again on top of the winner
/// if another version with the same number wins.
enum PendingChange: Codable, Sendable {
    case add(Keyring.Device, Keyring.Details)
    /// Devices to remove, each with the last of its logs that this device
    /// had read.
    case remove([String: Int])
    /// This device's old ID replaced by a new one, after its database went
    /// back. Signed with the old ID's keys.
    case replace(old: String, lastLog: Int, new: Keyring.Device)
    /// A new recovery code, approved with the current one. Both codes wait in
    /// the Keychain, under this ID, until the version can't
    /// lose any more.
    case recovery(String)

    var needsNewKey: Bool {
        switch self {
        case .add: false
        case .remove, .replace, .recovery: true
        }
    }
}

/// A keyring change this device wrote, and the name of the version it wrote.
struct PendingRecord: Codable, Sendable {
    var change: PendingChange
    var name: String
}
