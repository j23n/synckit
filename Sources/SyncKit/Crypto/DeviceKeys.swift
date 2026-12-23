import Crypto
import Foundation
#if canImport(Security)
import Security
#endif

/// Holds this device's secrets: its keys in the vault, and the key to its own
/// copy. In the app that is the Keychain, set so that nothing leaves the device
/// or ends up in a backup. ``read(_:)`` returns `nil` only for a secret that
/// isn't there, and throws while the Keychain is locked.
public protocol SecretStore: Sendable {
    func read(_ name: String) throws -> Data?
    func write(_ name: String, _ data: Data) throws
    func remove(_ name: String) throws
}

/// Two signatures over the same bytes. Both must hold, so a forger would have
/// to break ML-DSA and P-256.
struct Signatures: Codable, Sendable, Equatable {
    static let mldsaSize = 3309, p256Size = 64

    var mldsa: Data
    var p256: Data
}

/// What other devices need to seal keys to a device and to check its
/// signatures.
struct PublicKeys: Codable, Sendable, Hashable {
    /// X-Wing, which combines ML-KEM-768 and X25519.
    var agreement: Data
    var mldsa: Data
    var p256: Data

    /// Whether the keys have the sizes they must have. Every later version
    /// of the keyring carries them.
    var haveRightSizes: Bool { agreement.count == 1216 && mldsa.count == 1952 && p256.count == 65 }

    /// The ID of the device with these keys: the first 16 bytes of
    /// SHA-256("j23n-sync/1/device-id\0" + the three keys), as a UUID. So
    /// nobody can add another device under its ID.
    var deviceID: String {
        let bytes = Data(SHA256.hash(data: SyncFormat.label("device-id\0") + agreement + mldsa + p256).prefix(16))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)).uuidString.lowercased() }
    }

    func verify(_ signatures: Signatures, over message: Data) -> Bool {
        guard let first = try? MLDSA65.PublicKey(rawRepresentation: mldsa),
              let second = try? P256.Signing.PublicKey(x963Representation: p256),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signatures.p256) else { return false }
        return first.isValidSignature(signatures.mldsa, for: message) && second.isValidSignature(signature, for: message)
    }
}

/// The private side. Signing keys sit in the Secure Enclave where there is
/// one.
struct PrivateKeys: Sendable {
    enum Signing: Codable, Sendable {
        case software(Data)
        case enclave(Data)
    }

    private struct Stored: Codable {
        var agreementSeed: Data
        var mldsa: Signing
        var p256: Signing
    }

    private let stored: Stored
    let publicKeys: PublicKeys

    private init(_ stored: Stored) throws {
        self.stored = stored
        let agreement = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: stored.agreementSeed, publicKey: nil)
        publicKeys = PublicKeys(
            agreement: agreement.publicKey.rawRepresentation,
            mldsa: try Self.mldsaPublicKey(stored.mldsa),
            p256: try Self.p256PublicKey(stored.p256))
    }

    /// Makes new random keys: signing keys in the Secure Enclave when
    /// `enclave` is set and there is one.
    static func generate(enclave: Bool = true) throws -> PrivateKeys {
        let agreement = try XWingMLKEM768X25519.PrivateKey()
        #if canImport(CryptoKit)
        // Sync also runs in the background, while the device is locked.
        if enclave, SecureEnclave.isAvailable,
           let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil),
           let mldsa = try? SecureEnclave.MLDSA65.PrivateKey(accessControl: access),
           let p256 = try? SecureEnclave.P256.Signing.PrivateKey(accessControl: access) {
            return try PrivateKeys(Stored(
                agreementSeed: agreement.seedRepresentation, mldsa: .enclave(mldsa.dataRepresentation),
                p256: .enclave(p256.dataRepresentation)))
        }
        #endif
        return try PrivateKeys(Stored(
            agreementSeed: agreement.seedRepresentation, mldsa: .software(MLDSA65.PrivateKey().seedRepresentation),
            p256: .software(P256.Signing.PrivateKey().rawRepresentation)))
    }

    /// Works out the same keys from the same secret every time, for the
    /// recovery code. `bytes` gives 32 bytes for a part: `x-wing`, `ml-dsa`
    /// or `p256/<attempt>`.
    static func derive(_ bytes: (String) -> SymmetricKey) throws -> PrivateKeys {
        func data(_ part: String) -> Data { bytes(part).withUnsafeBytes { Data($0) } }
        // Almost every 32-byte value is a valid P-256 key. Try the next one if not.
        for attempt in 0..<16 {
            let p256 = data("p256/\(attempt)")
            guard (try? P256.Signing.PrivateKey(rawRepresentation: p256)) != nil else { continue }
            return try PrivateKeys(Stored(agreementSeed: data("x-wing"), mldsa: .software(data("ml-dsa")), p256: .software(p256)))
        }
        throw SyncError.damaged("recovery keys")
    }

    init(serialized: Data) throws { try self.init(Wire.decode(Stored.self, from: serialized)) }
    func serialize() throws -> Data { try Wire.encode(stored) }

    func sign(_ message: Data) throws -> Signatures {
        Signatures(mldsa: try mldsaSignature(message), p256: try p256Signature(message))
    }

    func open(_ sealed: SealedKey, info: Data, authenticating context: Data) throws -> SymmetricKey {
        let key = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: stored.agreementSeed, publicKey: nil)
        var recipient = try HPKE.Recipient(
            privateKey: key, ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256, info: info,
            encapsulatedKey: sealed.encapsulated)
        return SymmetricKey(data: try recipient.open(sealed.ciphertext, authenticating: context))
    }

    private func mldsaSignature(_ message: Data) throws -> Data {
        switch stored.mldsa {
        case let .software(seed): return try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil).signature(for: message)
        case let .enclave(data):
            #if canImport(CryptoKit)
            return try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: data).signature(for: message)
            #else
            _ = data
            throw SyncError.damaged("device keys")
            #endif
        }
    }

    private func p256Signature(_ message: Data) throws -> Data {
        switch stored.p256 {
        case let .software(raw): return try P256.Signing.PrivateKey(rawRepresentation: raw).signature(for: message).rawRepresentation
        case let .enclave(data):
            #if canImport(CryptoKit)
            return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data).signature(for: message).rawRepresentation
            #else
            _ = data
            throw SyncError.damaged("device keys")
            #endif
        }
    }

    private static func mldsaPublicKey(_ key: Signing) throws -> Data {
        switch key {
        case let .software(seed): return try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil).publicKey.rawRepresentation
        case let .enclave(data):
            #if canImport(CryptoKit)
            return try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: data).publicKey.rawRepresentation
            #else
            _ = data
            throw SyncError.damaged("device keys")
            #endif
        }
    }

    private static func p256PublicKey(_ key: Signing) throws -> Data {
        switch key {
        case let .software(raw): return try P256.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation
        case let .enclave(data):
            #if canImport(CryptoKit)
            return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data).publicKey.x963Representation
            #else
            _ = data
            throw SyncError.damaged("device keys")
            #endif
        }
    }
}

/// A key sealed to one recipient with HPKE.
struct SealedKey: Codable, Sendable, Equatable {
    var encapsulated: Data
    var ciphertext: Data

    static func seal(_ key: SymmetricKey, to recipient: PublicKeys, info: Data, authenticating context: Data) throws -> SealedKey {
        let publicKey = try XWingMLKEM768X25519.PublicKey(rawRepresentation: recipient.agreement)
        var sender = try HPKE.Sender(recipientKey: publicKey, ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256, info: info)
        let ciphertext = try sender.seal(key.withUnsafeBytes { Data($0) }, authenticating: context)
        return SealedKey(encapsulated: sender.encapsulatedKey, ciphertext: ciphertext)
    }
}
