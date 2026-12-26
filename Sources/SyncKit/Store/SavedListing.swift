import Crypto
import Foundation

/// The list of a ``CloudKitObjectStore`` or a ``ServiceObjectStore`` between two
/// starts of the app, in an encrypted file with a key of its own. Whatever goes
/// wrong with it, the names are fetched again.
struct SavedListing<Listing: Codable & Sendable>: Sendable {
    let url: URL
    let secrets: any SecretStore
    /// Such as `cloud-listing`, for the key's name and what's authenticated.
    var purpose = "cloud-listing"

    private var keyName: String { purpose + "-key" }
    private var context: Data { Data("j23n-sync/1/local/\(purpose)".utf8) }

    func read() -> Listing? {
        guard let key = try? secrets.read(keyName), key.count == 32, let data = try? Data(contentsOf: url),
              let box = try? AES.GCM.SealedBox(combined: data),
              let content = try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: context) else { return nil }
        return try? Wire.decode(Listing.self, from: content)
    }

    func write(_ listing: Listing) {
        do {
            // Throws while the Keychain is locked. A key that's there stays.
            var key = try secrets.read(keyName)
            if key?.count != 32 {
                let new = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                try secrets.write(keyName, new)
                key = new
            }
            guard let key, let sealed = try AES.GCM.seal(Wire.encode(listing), using: SymmetricKey(data: key), authenticating: context).combined else { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sealed.write(to: url, options: .atomic)
        } catch {
            // An old list with its token is as good: the changes since then
            // are fetched again.
        }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
