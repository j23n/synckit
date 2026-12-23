import Crypto
import Foundation

public enum SyncError: Error, Equatable, Sendable {
    /// An object that can't be decoded or opened.
    case damaged(String)
    /// The signature is missing, wrong, or by a device that doesn't count.
    case untrusted(String)
    /// Sealed under a vault key, or written under a keyring version, that
    /// this device hasn't seen: the store may not show it yet.
    case unknownKeyring(String)
    /// The store already has a vault for this app: join it instead.
    case alreadySetUp
    /// This device isn't in a vault, or not joining with that code.
    case notSetUp
    /// This device can't do that yet: it's still reading what the vault has,
    /// or waits for something that the store doesn't show. Sync, then try
    /// again.
    case notReady
    /// A device can't remove itself.
    case thisDevice
    /// This device was removed on another one.
    case removed
    case wrongCode
    case codeExpired
    /// The store doesn't show everything that the vault's devices wrote.
    case incomplete
    /// The store has versions of the list of devices that can't be checked,
    /// because they or one they build on are missing or damaged. A device of
    /// the vault puts them back when it syncs. To go on without what they
    /// say, pick a side (``SyncEngine/keyringSides(with:)``).
    case keyringIncomplete
    /// The sides of the vault don't agree that this device is in it, so it
    /// can't be kept. Add it again afterwards.
    case notOnEverySide(String)
    /// The vault uses a newer format than this app knows.
    case needsNewerApp
    /// The recovery code was changed on several devices at once, and this one
    /// is on neither side, or devices removed each other, and this one comes
    /// from outside. The recovery code settles it.
    case keyringStalemate
    /// The store holds something else under a name this device wrote.
    case replaced(String)
    /// The entity was deleted, and may already be erased on other devices.
    /// Bring it back as a copy under a new ID.
    case deleted(EntityID)
    /// The entity's document has become too big to sync.
    case tooLarge(EntityID)
    /// Automerge couldn't go on with the entity's document after this edit, so
    /// it wasn't saved. That's so for an increment of a counter in a list.
    case unsound(EntityID)
    /// Another engine, perhaps in another process, has the folder open.
    case inUse
    /// The folder can't be read: its key isn't in the ``SecretStore``, or
    /// isn't the right one. That's so when the folder came from another
    /// device, because the key never leaves its own. Edits that hadn't gone
    /// out are only in there, so tell the person before you delete the folder.
    /// Then this device can join the vault as a new one.
    case unreadableCopy
    /// This device doesn't have the content of a blob that hasn't gone up, or
    /// its file was changed. Attach the file again, or if it has gone up, evict
    /// it and download it again.
    case contentLost(BlobReference)
    /// The blob isn't in the store yet: the device that added it is still
    /// uploading it, or the store doesn't show it yet.
    case notUploadedYet(BlobReference)
    /// The blob's content isn't on this device: download it first.
    case notDownloaded(BlobReference)
}

/// Seals each object with its own AES-256 key, wrapped with AES-KW under a
/// key derived from a vault key (docs/FORMAT.md, "Sealed objects").
struct Sealer: Sendable {
    static let magic = Data("JSY1".utf8)
    static let headerSize = 4 + 8 + 40

    let vault: String
    /// Vault keys by key ID: the current one, earlier ones, and those of
    /// keyring versions that lost, for reading only.
    var keys: [Data: SymmetricKey]
    var current: Data

    init(vault: String, current key: SymmetricKey) {
        self.vault = vault
        let id = Self.keyID(key, vault: vault)
        keys = [id: key]
        current = id
    }

    var currentKey: SymmetricKey {
        get throws {
            guard let key = keys[current] else { throw SyncError.damaged("vault key") }
            return key
        }
    }

    /// The first 8 bytes of HKDF-SHA256(key, salt: vault ID, info: key-id).
    static func keyID(_ key: SymmetricKey, vault: String) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(vault.utf8), info: SyncFormat.label("key-id"), outputByteCount: 8)
            .withUnsafeBytes { Data($0) }
    }

    /// Which vault key a sealed object names.
    static func keyID(of object: Data) -> Data? {
        object.count >= headerSize ? Data(object.dropFirst(4).prefix(8)) : nil
    }

    mutating func add(_ key: SymmetricKey) { keys[Self.keyID(key, vault: vault)] = key }

    private func wrappingKey(_ id: Data) throws -> SymmetricKey {
        guard let key = keys[id] else { throw SyncError.unknownKeyring(id.hex) }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(vault.utf8), info: SyncFormat.label("wrap"), outputByteCount: 32)
    }

    /// Pads `data` (unless `padded` is false, as for the keyring's own keys
    /// and details), then encrypts it under a new object key. The name is
    /// part of what is authenticated, so an object moved to another name
    /// can't be opened.
    func seal(_ data: Data, name: String, padded: Bool = true) throws -> Data {
        let key = SymmetricKey(size: .bits256)
        let header = try Self.magic + current + AES.KeyWrap.wrap(key, using: wrappingKey(current))
        guard let sealed = try AES.GCM.seal(padded ? Wire.pad(data) : data, using: key, authenticating: header + Data(name.utf8)).combined else {
            throw SyncError.damaged(name)
        }
        return header + sealed
    }

    func open(_ object: Data, name: String, padded: Bool = true) throws -> Data {
        let object = Data(object)
        guard object.count >= Self.headerSize + 28, object.prefix(4) == Self.magic else { throw SyncError.damaged(name) }
        let header = object.prefix(Self.headerSize)
        let wrapping = try wrappingKey(Data(header[4..<12]))
        do {
            let key = try AES.KeyWrap.unwrap(header.suffix(40), using: wrapping)
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: object.dropFirst(Self.headerSize)), using: key,
                                          authenticating: header + Data(name.utf8))
            return padded ? try Wire.unpad(plain) : plain
        } catch { throw SyncError.untrusted(name) }
    }
}
