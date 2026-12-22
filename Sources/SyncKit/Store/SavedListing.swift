import Crypto
import Foundation

/// The list of a ``CloudKitObjectStore`` between two starts of the app, in an
/// encrypted file with a key of its own. Whatever goes wrong with it, the names
/// are fetched again.
struct SavedListing: Sendable {
    static let keyName = "cloud-listing-key"
    private static let context = Data("j23n-sync/1/local/cloud-listing".utf8)

    let url: URL
    let secrets: any SecretStore

    func read() -> Listing? {
        guard let key = try? secrets.read(Self.keyName), key.count == 32, let data = try? Data(contentsOf: url),
              let box = try? AES.GCM.SealedBox(combined: data),
              let content = try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Self.context) else { return nil }
        return try? Wire.decode(Listing.self, from: content)
    }

    func write(_ listing: Listing) {
        do {
            // Throws while the Keychain is locked. A key that's there stays.
            var key = try secrets.read(Self.keyName)
            if key?.count != 32 {
                let new = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                try secrets.write(Self.keyName, new)
                key = new
            }
            guard let key, let sealed = try AES.GCM.seal(Wire.encode(listing), using: SymmetricKey(data: key), authenticating: Self.context).combined else { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sealed.write(to: url, options: .atomic)
        } catch {
            // An old list with its token is as good: the changes since then
            // are fetched again.
        }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
