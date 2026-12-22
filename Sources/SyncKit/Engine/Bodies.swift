import Crypto
import Foundation

/// The signed envelope inside every sealed object but a blob's (docs/FORMAT.md,
/// "Sealed objects").
struct Envelope: Codable, Sendable {
    var signer: String
    /// The ID of the keyring version the signer follows.
    var keyring: Data
    var signatures: Signatures
    /// The compressed, encoded value.
    var body: Data

    static func message(name: String, keyring: Data, body: Data) -> Data {
        SyncFormat.label("object\0") + Data("\(name)\0".utf8) + keyring + body
    }
}

/// A value from another device with numbers to count with.
protocol Counting { var isSound: Bool { get } }
extension LogBody: Counting { var isSound: Bool { Wire.areCounts(after) } }
extension SnapshotIndex: Counting { var isSound: Bool { Wire.areCounts(covers) && (0...1 << 20).contains(parts) && erased.count.isMultiple(of: 16) } }
extension SeenBody: Counting { var isSound: Bool { Wire.areCounts(applied) && Wire.areCounts(missing ?? [:]) } }
extension PairReply: Counting { var isSound: Bool { Wire.areCounts(applied) && Wire.isCount(version) } }

/// Says that someone deleted an entity, having seen it at `heads`.
struct Tombstone: Codable, Sendable, Hashable {
    /// The hashes of the changes the person had seen, 32 bytes each, joined.
    var heads: Data
    var at: Date
    /// The device it was deleted on.
    var device: String
}

/// One entity's news, as a log carries it.
struct Operation: Codable, Sendable {
    var entity: String
    /// Automerge's encoded changes since the last log, and the document's
    /// heads with them. A reader that doesn't have those heads afterwards
    /// misses something they build on.
    var changes: Data?
    var heads: Data?
    var tombstones: [Tombstone]?
}

struct LogBody: Codable, Sendable {
    /// How far the writer had read every other device's log, so edits are
    /// applied after the ones they build on.
    var after: [String: Int]
    var operations: [Operation]
}

struct SnapshotIndex: Codable, Sendable {
    /// How far the writer had read every log, its own included.
    var covers: [String: Int]
    var at: Date
    /// How many parts there are.
    var parts: Int
    /// References to blobs that no document refers to any more but that may
    /// still be in the store.
    var dropped: [String]
    /// The random names of every erased entity, 16 bytes each, joined.
    var erased: Data
}

struct SnapshotPart: Codable, Sendable {
    var entities: [SnapshotEntity]
}

struct SnapshotEntity: Codable, Sendable {
    var entity: String
    /// `Document.save()`.
    var document: Data
    var tombstones: [Tombstone]?
}

struct SeenBody: Codable, Sendable, Equatable {
    /// How far the writer has read every log, its own included.
    var applied: [String: Int]
    /// By device, a log that the writer hasn't got past in a day, because it
    /// or one it builds on is damaged or gone. Someone who has it answers with
    /// a snapshot.
    var missing: [String: Int]?
    /// The ID of the keyring version the writer follows.
    var keyring: Data
    var at: Date
    /// The format versions the writer can use.
    var formats: [Int]
}

/// That a device follows a keyring version (docs/FORMAT.md, "Forks").
struct AckBody: Codable, Sendable {
    var version: Int
    var id: Data
}

// The four messages that add a device, each protected with the pairing code
// (docs/FORMAT.md, "Adding a device").

struct PairCommit: Codable, Sendable {
    /// The SHA-256 of the request's encoded bytes.
    var hash: Data
}

struct PairOffer: Codable, Sendable {
    var vault: String
    /// The ID of the keyring version the offering device follows.
    var keyring: Data
    var nonce: Data
}

struct PairRequest: Codable, Sendable {
    var device: Keyring.Device
    var details: Keyring.Details
    var nonce: Data
}

struct PairReply: Codable, Sendable {
    var version: Int
    var id: Data
    var requester: PublicKeys
    /// How far the offering device had read every log. The new device reads
    /// at least that much before it edits anything.
    var applied: [String: Int]
}

/// The six digits two devices show while pairing: the first 4 bytes of
/// SHA-256("j23n-sync/1/pair/confirm\0" + offer bytes + request bytes),
/// over the encoded messages before sealing, big-endian, mod 1,000,000.
func confirmationNumber(offer: Data, request: Data) -> String {
    let digest = Array(SHA256.hash(data: SyncFormat.label("pair/confirm\0") + offer + request))
    return String(format: "%06d", UInt32(bytes: digest.prefix(4)) % 1_000_000)
}
