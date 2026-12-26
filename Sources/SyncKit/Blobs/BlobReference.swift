import Crypto
import Foundation

/// Points from an entity's document to a blob (docs/FORMAT.md, "Blobs"). It's
/// stored as text, `<writer>/<random>/<size>/<hash>`, in the document's root
/// field `blob.<name>`.
public struct BlobReference: Sendable, Hashable, Codable, CustomStringConvertible {
    /// The most bytes of content in one chunk: with its length in front,
    /// exactly 4 MiB, which needs no padding.
    static let chunkSize = 4 * 1024 * 1024 - 4
    static let fieldPrefix = "blob."

    /// The device ID the blob was added under.
    let writer: String
    /// A lowercase UUID.
    let random: String
    /// How many bytes the content has.
    public let size: Int
    /// The SHA-256 of the chunks' SHA-256 hashes, joined.
    public let hash: Data

    /// What names the blob's objects and its file: from the whole reference,
    /// so that one with another size or hash can't touch this one's.
    var id: String { Data(SHA256.hash(data: Data(description.utf8)).prefix(16)).hex }
    var chunks: Int { Self.chunks(size) }
    static func chunks(_ size: Int) -> Int { max(1, (size + chunkSize - 1) / chunkSize) }

    /// The name of chunk `number`, from 1. Number 0 is the list of the
    /// chunks' hashes, which only a blob of more than one chunk has.
    func objectName(_ number: Int) -> String { objectPrefix + String(number) }
    /// How many bytes of content chunk `number` has.
    func objectSize(_ number: Int) -> Int { number == 0 ? chunks * 32 : min(Self.chunkSize, size - (number - 1) * Self.chunkSize) }
    var objectPrefix: String { "blob/\(writer)/\(id)/" }
    /// Every object of the blob.
    var objectNames: [String] {
        let prefix = objectPrefix
        return ((chunks > 1 ? 0 : 1)...chunks).map { prefix + String($0) }
    }
    var fileName: String { "\(writer)-\(id)" }
    /// What the file's key comes from. The blob's file has this name too until
    /// all of it is written.
    var keyName: String { Self.keyName(writer, random) }
    static func keyName(_ writer: String, _ random: String) -> String { "\(writer)-\(random)" }

    init(writer: String, random: String, size: Int, chunkHashes: [Data]) {
        self.writer = writer
        self.random = random
        self.size = size
        hash = Self.hash(chunkHashes)
    }

    static func hash(_ chunkHashes: [Data]) -> Data { Data(SHA256.hash(data: chunkHashes.reduce(Data(), +))) }

    /// `nil` when `text` isn't a reference in the form this app writes.
    public init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, Keyring.isDeviceID(parts[0]), Keyring.isDeviceID(parts[1]), let size = Int(parts[2]), (0...1 << 40).contains(size),
              let hash = Data(hex: parts[3]), hash.count == 32 else { return nil }
        writer = parts[0]
        random = parts[1]
        self.size = size
        self.hash = hash
        guard description == text else { return nil }
    }

    public var description: String { "\(writer)/\(random)/\(size)/\(hash.hex)" }

    public init(from decoder: any Decoder) throws {
        guard let reference = BlobReference(try decoder.singleValueContainer().decode(String.self)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a blob reference"))
        }
        self = reference
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
