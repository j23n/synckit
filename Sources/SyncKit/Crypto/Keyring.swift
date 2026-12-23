import Crypto
import Foundation

/// Who may read the vault, and the vault key sealed to each of them
/// (docs/FORMAT.md, "The keyring"). Every version is signed by a device of the
/// version before it, so the store can't add a device of its own.
struct Keyring: Sendable {
    static let recoveryID = "recovery"
    static let prefix = "keys/"
    /// The biggest version a device reads.
    static let mostBytes = 16_000_000
    /// How many devices, with the removed ones, a version may have that adds
    /// one, or that gives one a new ID. Without a limit, a stolen device could
    /// fill a version so that none fits after it.
    static let mostDevices = 1000, mostWithNewIDs = 2000
    /// Beyond this many older vault keys, a version passes on only those of
    /// versions that its writer knows.
    static let mostUnknownKeys = 4096

    struct Device: Codable, Sendable, Equatable {
        var id: String
        var keys: PublicKeys
        var addedAt: Date

        /// Whether the ID is the one that goes with the keys.
        var hasOwnID: Bool { keys.haveRightSizes && id == keys.deviceID }
    }

    struct Removed: Codable, Sendable, Equatable {
        var id: String
        var keys: PublicKeys
        /// The last of its logs that the removing device had read.
        var lastLog: Int
        /// The tag (``LogTag``) of that log, where it's known. Whoever read
        /// another one under that number reads this one in a snapshot.
        var tag: Data?
    }

    struct Details: Codable, Sendable, Equatable {
        var name: String
        /// The kind of device, such as `mac`, `iphone` or `ipad`.
        var kind: String

        /// The same, cut to what every version can carry.
        var short: Details {
            func cut(_ text: String, _ length: Int) -> String { String(String.UnicodeScalarView(text.unicodeScalars.prefix(length))) }
            return Details(name: cut(name, 100), kind: cut(kind, 20))
        }
    }

    struct SealedVaultKey: Codable, Sendable { var recipient: String; var key: SealedKey }
    struct EarlierKey: Codable, Sendable { var keyID: Data; var key: Data }

    struct Payload: Codable, Sendable {
        var format: Int
        var app: String
        var vault: String
        var version: Int
        /// The parent version's ID, empty in version 1.
        var parent: Data
        /// The device that signed it, or `recovery`.
        var signer: String
        var createdAt: Date
        var devices: [Device]
        var removed: [Removed]
        var recovery: PublicKeys
        var keyID: Data
        var vaultKeys: [SealedVaultKey]
        /// Older vault keys, sealed with the current one.
        var earlier: [EarlierKey]
        /// Names of devices, also of those removed, sealed because the store
        /// has no need for them.
        var details: Data
        /// Versions on another side where the recovery code was changed, which
        /// the person gave up when they made this change ("Forks").
        var settles: [Data]?
    }

    struct Signed: Codable, Sendable {
        var payload: Data
        var signatures: Signatures
        /// On version 1 and on every version that changes `recovery`, so a
        /// recovery code can tell the real vault from one the store made up.
        var recoveryProof: Signatures?
    }

    /// A version that decoded, before anyone opened it.
    struct Checked: Sendable {
        var payload: Payload
        var signed: Signed
        var object: Data
        /// The SHA-256 of the payload's bytes: objects with the same payload
        /// are the same version, whatever their wrapping.
        var id: Data { Keyring.id(signed.payload) }
        var version: Int { payload.version }
        var name: String { Keyring.name(payload.version, id) }
    }

    let checked: Checked
    let sealer: Sealer
    let details: [String: Details]
    /// Keys of versions that weren't followed, by key ID, with the devices
    /// that those versions removed. A later version passes such a key on only
    /// when it lists none of them.
    var withheld: [Data: Set<String>] = [:]
    /// The key IDs of the vault keys that every device gets which opens this
    /// version. What `earlier` claims to hold may not open.
    var shared: Set<Data> = []
    /// The key IDs of all versions that this device knows.
    var knownKeys: Set<Data> = []

    var payload: Payload { checked.payload }
    var object: Data { checked.object }
    var vault: String { payload.vault }
    var version: Int { payload.version }
    var id: Data { checked.id }
    var name: String { checked.name }
    var devices: [Device] { payload.devices }
    var removed: [Removed] { payload.removed }
    var createdAt: Date { payload.createdAt }

    static func name(_ version: Int, _ id: Data) -> String { "\(prefix)\(version)/\(id.hex)" }
    static func id(_ payload: Data) -> Data { Data(SHA256.hash(data: payload)) }
    private static let hpkeInfo = SyncFormat.label("vault-key")
    static func message(_ payload: Data) -> Data { SyncFormat.label("keyring\0") + payload }
    /// What a recovery key signs to prove a version, so that nobody can make
    /// a proof out of an ordinary signature by the same key.
    static func proofMessage(_ payload: Data) -> Data { SyncFormat.label("recovery-proof\0") + payload }
    private static func context(_ vault: String, _ recipient: String, _ keyID: Data) -> Data {
        Data("\(vault)|\(recipient)|\(keyID.hex)".utf8)
    }

    /// `keys/<version>/<ID>` read back as its parts; `nil` for other names.
    static func parse(_ name: String) -> (version: Int, id: String)? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "keys", let version = SyncEngine.number(String(parts[1])), parts[2].count == 64,
              parts[2].allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return (version, String(parts[2]))
    }

    /// Whether `id` is a lowercase UUID, as every device ID is.
    static func isDeviceID(_ id: String) -> Bool {
        id.count == 36 && UUID(uuidString: id) != nil && id == id.lowercased()
    }

    func keys(of device: String) -> PublicKeys? {
        devices.first { $0.id == device }?.keys
    }

    func isCurrent(_ device: String) -> Bool { devices.contains { $0.id == device } }

    // MARK: Writing versions

    /// Version 1 of a new vault.
    static func create(app: String, keys: PrivateKeys, details: Details, recovery: PrivateKeys, now: Date) throws -> Keyring {
        let vault = UUID().uuidString.lowercased(), device = keys.publicKeys.deviceID
        let sealer = Sealer(vault: vault, current: SymmetricKey(size: .bits256))
        let payload = Payload(
            format: SyncFormat.version, app: app, vault: vault, version: 1, parent: Data(), signer: device, createdAt: now,
            devices: [Device(id: device, keys: keys.publicKeys, addedAt: now)], removed: [], recovery: recovery.publicKeys,
            keyID: sealer.current, vaultKeys: [], earlier: [], details: Data())
        return try make(payload, sealer: sealer, details: [device: details], keys: keys, proof: recovery)
    }

    /// The child of this version, signed by `signer`. With `newKey`, the
    /// child uses that vault key. It gives its devices every other key that
    /// this one can read with, those of versions that lost included.
    func child(signer: String, keys: PrivateKeys, now: Date, newKey: SymmetricKey? = nil,
               proof: PrivateKeys? = nil, mayBeInvalid: Bool = false, _ change: (inout Payload, inout [String: Details]) -> Void) throws -> Keyring {
        var payload = payload, details = details, sealer = sealer
        payload.version += 1
        payload.parent = id
        payload.signer = signer
        payload.createdAt = now
        payload.settles = nil
        change(&payload, &details)
        if let newKey {
            sealer.add(newKey)
            sealer.current = Sealer.keyID(newKey, vault: vault)
            payload.keyID = sealer.current
        }
        let devices = Set(payload.devices.map(\.id))
        var next = try Self.make(payload, sealer: sealer, details: details, keys: keys, proof: proof,
                                 withholding: Set(withheld.filter { !$0.value.isDisjoint(with: devices) }.keys), knownKeys: knownKeys)
        next.withheld = withheld
        next.knownKeys = knownKeys
        guard mayBeInvalid || (next.object.count <= Self.mostBytes && Self.isValidChild(next.checked, of: checked)) else { throw SyncError.damaged(next.name) }
        return next
    }

    private static func make(_ base: Payload, sealer: Sealer, details: [String: Details], keys: PrivateKeys,
                             proof: PrivateKeys?, withholding: Set<Data> = [], knownKeys: Set<Data> = []) throws -> Keyring {
        var payload = base
        let vaultKey = try sealer.currentKey
        let recipients = payload.devices.map { ($0.id, $0.keys) } + [(recoveryID, payload.recovery)]
        // Sealed again each time: a stolen device may have written an entry
        // that doesn't open, and only its recipient can tell.
        payload.vaultKeys = try recipients.map { id, publicKeys in
            let context = context(payload.vault, id, payload.keyID)
            do {
                return SealedVaultKey(recipient: id, key: try SealedKey.seal(vaultKey, to: publicKeys, info: hpkeInfo, authenticating: context))
            } catch where id != recoveryID {
                // A device in the vault may add one with a key that nobody
                // can seal to. That must not stop every later change.
                return SealedVaultKey(recipient: id, key: SealedKey(encapsulated: Data(), ciphertext: Data()))
            }
        }
        var earlier = sealer.keys.filter { $0.key != sealer.current && !withholding.contains($0.key) }
        if earlier.count > mostUnknownKeys { earlier = earlier.filter { knownKeys.contains($0.key) } }
        payload.earlier = try earlier.sorted { $0.key.hex < $1.key.hex }.map {
            EarlierKey(keyID: $0.key, key: try sealer.seal($0.value.withUnsafeBytes { Data($0) }, name: "earlier/\($0.key.hex)", padded: false))
        }
        let named = Set((payload.devices.map(\.id) + payload.removed.map(\.id)))
        let details = details.filter { named.contains($0.key) }.mapValues(\.short)
        payload.details = try sealer.seal(Wire.encode(details), name: "details/\(payload.version)")
        let bytes = try Wire.encode(payload)
        let signed = Signed(payload: bytes, signatures: try keys.sign(message(bytes)),
                            recoveryProof: try proof?.sign(proofMessage(bytes)))
        let object = try Wire.encode(signed)
        return Keyring(checked: Checked(payload: payload, signed: signed, object: object), sealer: sealer, details: details,
                       shared: Set(earlier.keys).union([sealer.current]))
    }

    // MARK: Checking versions

    static func decode(_ object: Data) throws -> Checked {
        do {
            guard object.count <= mostBytes else { throw SyncError.damaged("keys") }
            let signed = try Wire.decode(Signed.self, from: object)
            let payload = try Wire.decode(Payload.self, from: signed.payload)
            guard Wire.isCount(payload.version), payload.removed.allSatisfy({ Wire.isCount($0.lastLog) && $0.tag.map { $0.count == LogTag.size } != false }) else { throw SyncError.damaged("keys") }
            return Checked(payload: payload, signed: signed, object: object)
        } catch { throw SyncError.damaged("keys") }
    }

    /// Whether `child` is a valid first version: signed by its only device,
    /// with a recovery proof.
    static func isValidFirst(_ child: Checked, app: String) -> Bool {
        let payload = child.payload
        guard payload.version == 1, payload.parent.isEmpty, payload.app == app, payload.removed.isEmpty,
              payload.devices.count == 1, let device = payload.devices.first, device.id == payload.signer,
              device.hasOwnID, payload.recovery.haveRightSizes, isSealedToAll(payload), let proof = child.signed.recoveryProof else { return false }
        let message = message(child.signed.payload)
        return device.keys.verify(child.signed.signatures, over: message) && payload.recovery.verify(proof, over: proofMessage(child.signed.payload))
    }

    /// Whether `child` is a valid child of `parent` (docs/FORMAT.md, "Checking
    /// a version").
    static func isValidChild(_ child: Checked, of parent: Checked) -> Bool {
        let c = child.payload, p = parent.payload
        guard c.vault == p.vault, c.app == p.app, c.format >= p.format, c.version == p.version + 1, c.parent == parent.id else {
            return false
        }
        let signer = c.signer == recoveryID ? p.recovery : p.devices.first { $0.id == c.signer }?.keys
        guard let signer, signer.verify(child.signed.signatures, over: message(child.signed.payload)) else { return false }
        let removedIDs = Set(c.removed.map(\.id)), currentIDs = Set(c.devices.map(\.id))
        // What an earlier version said about a device never changes: its
        // keys, and once it's removed, its last log.
        guard removedIDs.count == c.removed.count, currentIDs.count == c.devices.count, removedIDs.isDisjoint(with: currentIDs),
              isSealedToAll(c), p.removed.allSatisfy(c.removed.contains) else { return false }
        let parentKeys = Dictionary(p.devices.map { ($0.id, $0.keys) }) { first, _ in first }
        guard c.devices.allSatisfy({ parentKeys[$0.id] == nil || parentKeys[$0.id] == $0.keys }) else { return false }
        let newlyRemoved = c.removed.filter { !p.removed.contains($0) }
        guard newlyRemoved.allSatisfy({ parentKeys[$0.id] == $0.keys }),
              Set(parentKeys.keys).isSubset(of: currentIDs.union(removedIDs)) else { return false }
        let added = c.devices.filter { parentKeys[$0.id] == nil }
        guard added.allSatisfy(\.hasOwnID), c.recovery.haveRightSizes else { return false }
        // A device takes itself out only to go on under one new ID. Then
        // whoever removes the new one removes the old one too.
        let takesNewID = newlyRemoved.contains { $0.id == c.signer }
        if takesNewID, newlyRemoved.count != 1 || added.count != 1 { return false }
        if !added.isEmpty, c.signer != recoveryID {
            guard c.devices.count + c.removed.count <= (takesNewID ? mostWithNewIDs : mostDevices) else { return false }
        }
        let changesRecovery = c.recovery != p.recovery
        if !newlyRemoved.isEmpty || changesRecovery, c.keyID == p.keyID { return false }
        if changesRecovery {
            guard c.signer == recoveryID, let proof = child.signed.recoveryProof, c.recovery.verify(proof, over: proofMessage(child.signed.payload)) else { return false }
        }
        return true
    }

    /// Whether the signer that a version names signed it, valid or not.
    static func isSigned(_ child: Checked, onTopOf parent: Checked) -> Bool {
        let c = child.payload, p = parent.payload, message = message(child.signed.payload)
        let signer = c.signer == recoveryID ? p.recovery : p.devices.first { $0.id == c.signer }?.keys
        guard signer?.verify(child.signed.signatures, over: message) == true else { return false }
        return c.recovery == p.recovery || child.signed.recoveryProof.map { c.recovery.verify($0, over: proofMessage(child.signed.payload)) } == true
    }

    /// Whether each device and the recovery key has the vault key once.
    /// Whether it can be opened, only they can tell.
    private static func isSealedToAll(_ payload: Payload) -> Bool {
        payload.vaultKeys.map(\.recipient).sorted() == (payload.devices.map(\.id) + [recoveryID]).sorted()
    }

    // MARK: Opening versions

    /// Opens a checked version for `reader`. Throws `removed` when the reader
    /// is in its removed devices, `notSetUp` when it's in neither list.
    static func open(_ checked: Checked, reader: String, keys: PrivateKeys) throws -> Keyring {
        let payload = checked.payload
        guard let entry = payload.vaultKeys.first(where: { $0.recipient == reader }) else {
            throw payload.removed.contains { $0.id == reader } ? SyncError.removed : SyncError.notSetUp
        }
        let current: SymmetricKey
        do { current = try keys.open(entry.key, info: hpkeInfo, authenticating: context(payload.vault, reader, payload.keyID)) } catch {
            throw SyncError.damaged(checked.name)
        }
        var sealer = Sealer(vault: payload.vault, current: current)
        guard sealer.current == payload.keyID, current.bitCount == 256 else { throw SyncError.damaged(checked.name) }
        for earlier in payload.earlier {
            // One that doesn't open only costs what was sealed under it.
            guard let key = try? sealer.open(earlier.key, name: "earlier/\(earlier.keyID.hex)", padded: false), key.count == 32 else { continue }
            sealer.add(SymmetricKey(data: key))
        }
        // Names alone aren't worth stopping for.
        let details = (try? Wire.decode([String: Details].self, from: sealer.open(payload.details, name: "details/\(payload.version)"))) ?? [:]
        let named = Set((payload.devices.map(\.id) + payload.removed.map(\.id)))
        return Keyring(checked: checked, sealer: sealer, details: details.filter { named.contains($0.key) }.mapValues(\.short), shared: Set(sealer.keys.keys))
    }

    /// The same version with more keys for reading: those of versions that
    /// lost.
    func adding(readKeys: [Data: SymmetricKey]) -> Keyring {
        var sealer = sealer
        for (id, key) in readKeys where sealer.keys[id] == nil { sealer.keys[id] = key }
        return Keyring(checked: checked, sealer: sealer, details: details, withheld: withheld, shared: shared, knownKeys: knownKeys)
    }

    /// Another version, for whoever has the keys of this one but can't open
    /// that.
    func goingOn(from version: Checked) -> Keyring { Keyring(checked: version, sealer: sealer, details: details) }
}
