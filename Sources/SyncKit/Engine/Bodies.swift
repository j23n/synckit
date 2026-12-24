import Crypto
import Foundation

/// What every signed object holds under its encryption (docs/FORMAT.md,
/// "Sealed objects").
struct Envelope: Codable, Sendable {
    /// The ID of the keyring version the signer follows.
    var keyring: Data
    /// The compressed, encoded value.
    var body: Data
}

/// A sealed object followed by the signatures of the device that its name
/// names. They're outside the encryption, so a reader can tell what that device
/// wrote before it has the key.
enum SignedObject {
    static func message(_ sealed: Data, name: String, vault: String) -> Data {
        SyncFormat.label("object\0") + Data("\(vault)\0\(name)\0".utf8) + sealed
    }

    static func sign(_ sealed: Data, name: String, vault: String, keys: PrivateKeys) throws -> Data {
        let signatures = try keys.sign(message(sealed, name: name, vault: vault))
        guard signatures.mldsa.count == Signatures.mldsaSize, signatures.p256.count == Signatures.p256Size else { throw SyncError.damaged(name) }
        return sealed + signatures.mldsa + signatures.p256
    }

    /// The sealed part, once both signatures hold.
    static func open(_ object: Data, name: String, vault: String, signer: PublicKeys) throws -> Data {
        let object = Data(object), size = object.count - Signatures.mldsaSize - Signatures.p256Size
        guard size > 0 else { throw SyncError.damaged(name) }
        let sealed = Data(object.prefix(size)), rest = object.dropFirst(size)
        let signatures = Signatures(mldsa: Data(rest.prefix(Signatures.mldsaSize)), p256: Data(rest.suffix(Signatures.p256Size)))
        guard signer.verify(signatures, over: message(sealed, name: name, vault: vault)) else { throw SyncError.untrusted(name) }
        return sealed
    }
}

/// A value from another device with numbers to count with, or with something
/// that every other device then keeps and passes on.
protocol Checkable { var isSound: Bool { get } }
extension LogBody: Checkable {
    var isSound: Bool {
        Wire.areCounts(after) && previous.map { $0.count == LogTag.size } != false && operations.allSatisfy { ($0.tombstones ?? []).allSatisfy(\.isSound) }
    }
}
extension SnapshotPart: Checkable { var isSound: Bool { entities.allSatisfy { ($0.tombstones ?? []).allSatisfy(\.isSound) } } }
extension SnapshotIndex: Checkable { var isSound: Bool { Wire.areCounts(covers) && LogTag.areSound(tags) && (0...1 << 20).contains(parts) && erased.count.isMultiple(of: 16) } }
extension SeenBody: Checkable {
    var isSound: Bool { Wire.areCounts(applied) && LogTag.areSound(tags) && Wire.areCounts(missing ?? [:]) && (missingBlobs ?? []).count <= Self.mostMissingBlobs }
}
extension PairReply: Checkable { var isSound: Bool { Wire.areCounts(applied) && Wire.isCount(version) } }

/// Tells two logs with the same device and number apart: the first 8 bytes of
/// the random part of a log's name. A device whose database went back writes
/// other logs under numbers that the others have read already.
enum LogTag {
    static let size = 8

    static func of(_ random: String) -> Data? { UUID(uuidString: random).map { withUnsafeBytes(of: $0.uuid) { Data($0.prefix(size)) } } }

    static func areSound(_ tags: [String: Data]) -> Bool { tags.count < 1 << 16 && tags.values.allSatisfy { $0.count == size } }
}

/// Says that someone deleted an entity, having seen it at `heads`.
struct Tombstone: Codable, Sendable, Hashable {
    /// The most heads one has, and the most tombstones an entity keeps.
    static let mostHeads = 256, most = 32

    /// The hashes of the changes the person had seen, 32 bytes each, joined.
    var heads: Data
    var at: Date
    /// The device it was deleted on.
    var device: String
    /// Whether the person kept the entity after an edit had brought it back
    /// from this deletion. Then no device asks about it any more.
    var isKept: Bool?

    /// Whether it's the same deletion, kept or not.
    func isSame(as other: Tombstone) -> Bool { heads == other.heads && at == other.at && device == other.device }

    var isSound: Bool { heads.count.isMultiple(of: 32) && heads.count <= Self.mostHeads * 32 && Keyring.isDeviceID(device) }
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
    /// The tag (``LogTag``) of the writer's log before this one, where it's
    /// known. Whoever read another log under that number doesn't go on here.
    var previous: Data?
    var operations: [Operation]

    /// Throws when the changes in it are too much for one step. A stolen
    /// device could otherwise keep the app busy for hours.
    func check(within limit: HistoryLimit) throws {
        var room = limit
        for operation in operations { if let changes = operation.changes { try room.take(changes) } }
    }
}

struct SnapshotIndex: Codable, Sendable {
    /// How far the writer had read every log, its own included.
    var covers: [String: Int]
    /// The tag of each of those logs (``LogTag``), where it's known.
    var tags: [String: Data]
    var at: Date
    /// How many parts there are.
    var parts: Int
    /// References to blobs that no document refers to any more but that may
    /// still be in the store.
    var dropped: [String]
    /// The names of every erased entity (``EntityID/erasedName``), 16 bytes
    /// each, joined.
    var erased: Data
}

struct SnapshotPart: Codable, Sendable {
    var entities: [SnapshotEntity]

    /// As ``LogBody/check(within:)``.
    func check(within limit: HistoryLimit) throws {
        var room = limit
        for entity in entities { try room.take(entity.document) }
    }
}

struct SnapshotEntity: Codable, Sendable {
    var entity: String
    /// `Document.save()`.
    var document: Data
    var tombstones: [Tombstone]?
}

struct SeenBody: Codable, Sendable, Equatable {
    static let mostMissingBlobs = 256

    /// How far the writer has read every log, its own included.
    var applied: [String: Int]
    /// The tag of each of those logs (``LogTag``), where it's known.
    var tags: [String: Data] = [:]
    /// By device, a log that the writer hasn't got past in a day, because it
    /// or one it builds on is damaged or gone. Someone who has it answers with
    /// a snapshot.
    var missing: [String: Int]?
    /// Blobs that the writer couldn't fetch for a day, because the store lost
    /// or damaged some of them. Someone who has the file sends them again.
    var missingBlobs: [String]?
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
