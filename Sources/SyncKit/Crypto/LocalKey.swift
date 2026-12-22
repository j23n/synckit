import Crypto
import Foundation

/// The key to this device's own copy: its database and the files of its blobs
/// (docs/FORMAT.md, "On the device"). It's in the ``SecretStore`` and nowhere
/// else, so without it the folder can't be read.
struct LocalKey: Sendable {
    static let name = "local-key"

    private let secret: SymmetricKey

    private init?(_ data: Data) {
        guard data.count == 32 else { return nil }
        secret = SymmetricKey(data: data)
    }

    /// The stored key, or a new one when `isNew` says that there is nothing
    /// yet that another could open.
    static func load(from secrets: any SecretStore, isNew: Bool) throws -> LocalKey {
        if let stored = try secrets.read(name) {
            guard let key = LocalKey(stored) else { throw SyncError.unreadableCopy }
            return key
        }
        let data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        guard isNew, let key = LocalKey(data) else { throw SyncError.unreadableCopy }
        try secrets.write(name, data)
        return key
    }

    /// The database's key, as SQLCipher takes one that needs no stretching.
    var database: Data { derive("database").withUnsafeBytes { Data($0) } }

    /// The key to one blob's file.
    func blob(_ fileName: String) -> SymmetricKey { derive("blob/\(fileName)") }

    private func derive(_ purpose: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, info: Data("j23n-sync/1/local/\(purpose)".utf8), outputByteCount: 32)
    }
}
