import Crypto
import Foundation

/// The constants of the sync format (docs/FORMAT.md).
public enum SyncFormat {
    /// The version of the protocol SyncKit writes and reads.
    public static let version = 1
    /// The prefix of every label the format derives keys and signs with.
    static let label = "j23n-sync/1/"

    static func label(_ purpose: String) -> Data { Data((label + purpose).utf8) }
}

/// Letters and digits that are hard to mistake for one another.
enum CodeAlphabet {
    static let characters = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    static func random(_ count: Int) -> [Character] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in characters[Int(generator.next(upperBound: UInt32(characters.count)))] }
    }

    /// Drops spaces and dashes, and reads lowercase as uppercase. `nil` when
    /// something else doesn't belong.
    static func normalize(_ text: String) -> [Character]? {
        let kept = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        return kept.allSatisfy(characters.contains) ? Array(kept) : nil
    }

    static func groups(_ characters: [Character]) -> [String] {
        stride(from: 0, to: characters.count, by: 4).map { String(characters[$0..<min($0 + 4, characters.count)]) }
    }

    /// HKDF-SHA256 of the code's characters, salted with the app ID.
    static func key(_ characters: [Character], app: String, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(String(characters).utf8)),
            salt: Data(app.utf8), info: SyncFormat.label(info), outputByteCount: 32)
    }

    /// Two characters that catch typing mistakes in `secret`.
    static func checksum(_ secret: some Sequence<Character>, _ purpose: String) -> [Character] {
        let digest = Array(SHA256.hash(data: SyncFormat.label(purpose + "/" + String(secret))))
        return digest.prefix(2).map { characters[Int($0) % characters.count] }
    }
}

/// The way back in when every device is lost: eight groups of four
/// characters. Thirty are random, which is 150 bits; the last two catch
/// typing mistakes.
public struct RecoveryCode: Sendable, Equatable {
    public let groups: [String]
    private let characters: [Character]

    public init() {
        let secret = CodeAlphabet.random(30)
        characters = secret + CodeAlphabet.checksum(secret, Self.check)
        groups = CodeAlphabet.groups(characters)
    }

    /// `nil` when a character is wrong or missing.
    public init?(_ text: String) {
        guard let characters = CodeAlphabet.normalize(text), characters.count == 32,
              CodeAlphabet.checksum(characters.prefix(30), Self.check) == Array(characters.suffix(2)) else { return nil }
        self.characters = characters
        groups = CodeAlphabet.groups(characters)
    }

    public var text: String { groups.joined(separator: " ") }

    /// The recovery keys for `app`, the same every time for the same code.
    func keys(app: String) throws -> PrivateKeys {
        try .derive { CodeAlphabet.key(characters, app: app, info: "recovery/\($0)") }
    }

    private static let check = "recovery-check"
}

/// The one-time secret a new device scans or types: five groups of four
/// characters. Eighteen are random, which is 90 bits; the last two catch
/// typing mistakes. It never goes through the store. Both sides use it to
/// prove that their messages are genuine.
public struct PairingCode: Sendable, Equatable {
    /// The folder that the library syncs through, for the person to find it
    /// again on the new device.
    public struct Folder: Sendable, Equatable {
        /// Such as `Music`.
        public var name: String
        /// Where that is, such as `iCloud Drive`.
        public var place: String

        public init(name: String, place: String) { (self.name, self.place) = (name, place) }
    }

    /// The account that the library syncs through, for the person to sign in to
    /// the same one on the new device.
    public struct Service: Sendable, Equatable {
        public var kind: ServiceKind
        /// Such as `anna@example.org`. For Nextcloud, the server's address comes
        /// after the last `@`.
        public var account: String

        public init(kind: ServiceKind, account: String) { (self.kind, self.account) = (kind, account) }
    }

    public static let lifetime: TimeInterval = 10 * 60
    static let length = 20
    static let scheme = "j23n-pair:"
    private static let check = "pair-check", folderKind = "folder", serviceKind = "service"

    /// The app's ID, which salts the code's keys and is in the QR code.
    public let app: String
    public let groups: [String]
    /// Where the vault is, when it's in a folder. Only the QR code holds it, so
    /// it's `nil` for a code that the person typed.
    public let folder: Folder?
    /// The same for a vault in an account with a storage service.
    public let service: Service?
    /// Whether it was read from a QR code. Without a ``folder`` or a
    /// ``service``, the vault is then in iCloud.
    public let isScanned: Bool
    private let characters: [Character]

    /// - Parameters:
    ///   - folder: where the vault is, when it's in a folder.
    ///   - service: the same, when it's in an account.
    public init(app: String, folder: Folder? = nil, service: Service? = nil) {
        self.app = app
        self.folder = folder
        self.service = service
        isScanned = false
        let secret = CodeAlphabet.random(Self.length - 2)
        characters = secret + CodeAlphabet.checksum(secret, Self.check)
        groups = CodeAlphabet.groups(characters)
    }

    /// Reads typed characters or the contents of the QR code. `nil` for a
    /// code of another app, one that isn't whole, or one with a character that
    /// no code has. ``isLikelyMistyped`` finds the other mistakes.
    public init?(_ text: String, app: String) {
        self.app = app
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = Self.scheme + app + ":"
        isScanned = text.lowercased().hasPrefix(Self.scheme)
        var folder: Folder?, service: Service?
        if isScanned {
            guard text.hasPrefix(prefix) else { return nil }
            let parts = text.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            text = parts[0]
            if parts.count > 1 {
                // Another kind of place than this version knows.
                guard parts.count == 4, let name = parts[2].removingPercentEncoding, let place = parts[3].removingPercentEncoding else { return nil }
                switch parts[1] {
                case Self.folderKind: folder = Folder(name: name, place: place)
                case Self.serviceKind:
                    guard let kind = ServiceKind(rawValue: name) else { return nil }
                    service = Service(kind: kind, account: place)
                default: return nil
                }
            }
        }
        (self.folder, self.service) = (folder, service)
        guard let characters = CodeAlphabet.normalize(text), characters.count == Self.length else { return nil }
        self.characters = characters
        groups = CodeAlphabet.groups(characters)
    }

    /// Whether the last two characters don't fit the others. Then it has a
    /// typing mistake, or it's from a version of SyncKit whose codes were all
    /// random. So the app asks the person to compare it, and goes on when they
    /// say that it's the same.
    public var isLikelyMistyped: Bool { CodeAlphabet.checksum(characters.dropLast(2), Self.check) != Array(characters.suffix(2)) }

    public var text: String { groups.joined(separator: " ") }
    /// What the QR code holds: `j23n-pair:<app ID>:<the 20>`, and for a vault in
    /// a folder also `:folder:<its name>:<where it is>`, or for one in an account
    /// `:service:<which>:<the account's name>`. A version of SyncKit that
    /// doesn't know them doesn't take those.
    public var qrContent: String {
        let code = Self.scheme + app + ":" + String(characters)
        // An account's name isn't cut, because a server's address is in it.
        if let service { return [code, Self.serviceKind, Self.escape(service.kind.rawValue), Self.escape(service.account)].joined(separator: ":") }
        guard let folder else { return code }
        // A long name would make the squares too small to scan.
        let parts = [folder.name, folder.place].map { Self.escape(String($0.prefix(60))) }
        return ([code, Self.folderKind] + parts).joined(separator: ":")
    }

    private static func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }

    /// The same secret, whatever else the QR code said.
    public static func == (one: Self, other: Self) -> Bool { one.app == other.app && one.characters == other.characters }

    /// Where the two devices leave their messages.
    var place: String { "pair/" + key("place").withUnsafeBytes { Data($0.prefix(16)).hex } }

    func key(_ purpose: String) -> SymmetricKey { CodeAlphabet.key(characters, app: app, info: "pair/\(purpose)") }

    /// The name of the request or reply object.
    func name(_ purpose: String) -> String { "\(place)/\(purpose)" }

    /// Seals a message under the pairing key for `purpose` (`request` or
    /// `reply`), authenticating the object's name. Nothing secret is ever
    /// sent under the code: only public keys and a device name.
    func protect(_ message: Data, as purpose: String) throws -> Data {
        guard let combined = try AES.GCM.seal(message, using: key(purpose), authenticating: Data(name(purpose).utf8)).combined else {
            throw SyncError.damaged(purpose)
        }
        return combined
    }

    func open(_ data: Data, as purpose: String) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key(purpose), authenticating: Data(name(purpose).utf8))
    }
}
