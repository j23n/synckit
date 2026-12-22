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
}

/// The way back in when every device is lost: eight groups of four
/// characters. Thirty are random, which is 150 bits; the last two catch
/// typing mistakes.
public struct RecoveryCode: Sendable, Equatable {
    public let groups: [String]
    private let characters: [Character]

    public init() {
        let secret = CodeAlphabet.random(30)
        characters = secret + Self.checksum(secret)
        groups = CodeAlphabet.groups(characters)
    }

    /// `nil` when a character is wrong or missing.
    public init?(_ text: String) {
        guard let characters = CodeAlphabet.normalize(text), characters.count == 32,
              Self.checksum(Array(characters.prefix(30))) == Array(characters.suffix(2)) else { return nil }
        self.characters = characters
        groups = CodeAlphabet.groups(characters)
    }

    public var text: String { groups.joined(separator: " ") }

    /// The recovery keys for `app`, the same every time for the same code.
    func keys(app: String) throws -> PrivateKeys {
        try .derive { CodeAlphabet.key(characters, app: app, info: "recovery/\($0)") }
    }

    private static func checksum(_ secret: [Character]) -> [Character] {
        let digest = Array(SHA256.hash(data: SyncFormat.label("recovery-check/" + String(secret))))
        return digest.prefix(2).map { CodeAlphabet.characters[Int($0) % 32] }
    }
}

/// The one-time secret a new device scans or types: five groups of four
/// characters, 100 bits. It never goes through the store. Both sides use it
/// to prove that their messages are genuine.
public struct PairingCode: Sendable, Equatable {
    public static let lifetime: TimeInterval = 10 * 60
    static let length = 20
    static let scheme = "j23n-pair:"

    /// The app's ID, which salts the code's keys and is in the QR code.
    public let app: String
    public let groups: [String]
    private let characters: [Character]

    public init(app: String) {
        self.app = app
        characters = CodeAlphabet.random(Self.length)
        groups = CodeAlphabet.groups(characters)
    }

    /// Reads typed characters or the contents of the QR code. `nil` for a
    /// code of another app, or one with a wrong or missing character.
    public init?(_ text: String, app: String) {
        self.app = app
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = Self.scheme + app + ":"
        if text.lowercased().hasPrefix(Self.scheme) {
            guard text.hasPrefix(prefix) else { return nil }
            text = String(text.dropFirst(prefix.count))
        }
        guard let characters = CodeAlphabet.normalize(text), characters.count == Self.length else { return nil }
        self.characters = characters
        groups = CodeAlphabet.groups(characters)
    }

    public var text: String { groups.joined(separator: " ") }
    /// What the QR code holds: `j23n-pair:<app ID>:<the 20>`.
    public var qrContent: String { Self.scheme + app + ":" + String(characters) }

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
