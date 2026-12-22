import Crypto
import Foundation

/// The name of an entity, `<kind>:<name>` (docs/FORMAT.md, "Entities"), such
/// as `person:<UUID>` for something a person creates, or `month:2026-12` for
/// something with a natural key, so that two devices that create it offline
/// edit the same document.
public struct EntityID: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let kind: String
    public let name: String

    /// `nil` when a part is empty or has characters the format doesn't
    /// allow: lowercase letters, digits and `-` in a kind; those and `_/.:`
    /// in a name.
    public init?(kind: String, name: String) {
        guard !kind.isEmpty, !name.isEmpty, kind.count + name.count < 512,
              kind.unicodeScalars.allSatisfy(Self.isPlain),
              name.unicodeScalars.allSatisfy({ Self.isPlain($0) || "_/.:".unicodeScalars.contains($0) }) else { return nil }
        self.kind = kind
        self.name = name
    }

    /// Reads `<kind>:<name>`.
    public init?(_ text: String) {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        self.init(kind: String(text[..<colon]), name: String(text[text.index(after: colon)...]))
    }

    /// A new entity with a random UUID as its name.
    public static func random(kind: String) -> EntityID? { EntityID(kind: kind, name: UUID().uuidString.lowercased()) }

    public var description: String { kind + ":" + name }

    /// Whether the name is a random UUID. Only such an entity is erased after
    /// it's deleted, because nobody makes it again under the same ID.
    public var isRandom: Bool { Keyring.isDeviceID(name) }

    /// What stays of an entity with a random name once it's erased: the first
    /// 16 bytes of the SHA-256 of its ID. The kind is part of it, because an
    /// app may give two entities of different kinds the same UUID.
    var erasedName: Data? { isRandom ? Data(SHA256.hash(data: Data(description.utf8)).prefix(16)) : nil }

    public static func < (a: EntityID, b: EntityID) -> Bool { a.description < b.description }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = EntityID(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an entity ID"))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "-"
    }
}
