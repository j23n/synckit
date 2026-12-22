import Crypto
import Foundation

/// A blob's content on this device: its chunks one after another, each sealed
/// on its own, so that any part can be read without the rest
/// (docs/FORMAT.md, "On the device").
struct BlobFile: Sendable {
    /// The nonce and the tag that sealing adds to a chunk.
    private static let overhead = 12 + 16
    static let sealedChunkSize = BlobReference.chunkSize + overhead

    let url: URL
    let key: SymmetricKey

    /// Where chunk `number`, from 1, starts.
    static func offset(of number: Int) -> UInt64 { UInt64((number - 1) * sealedChunkSize) }

    private static func context(_ number: Int) -> Data { Data(String(number).utf8) }

    func seal(_ content: Data, number: Int) throws -> Data {
        guard let sealed = try AES.GCM.seal(content, using: key, authenticating: Self.context(number)).combined else {
            throw SyncError.damaged(url.lastPathComponent)
        }
        return sealed
    }

    /// Chunk `number`; `nil` when it's missing, cut short or changed.
    func chunk(_ number: Int, from handle: FileHandle) -> Data? {
        guard (try? handle.seek(toOffset: Self.offset(of: number))) != nil, let sealed = try? handle.read(upToCount: Self.sealedChunkSize),
              let box = try? AES.GCM.SealedBox(combined: sealed) else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: Self.context(number))
    }

    /// Seals a copy of `source` into this file, which must be new. Returns the
    /// hash of each chunk and the content's size.
    func write(contentsOf source: URL) throws -> (hashes: [Data], size: Int) {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try Data().write(to: url, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var hashes: [Data] = [], size = 0
        while true {
            let content = try input.read(upToCount: BlobReference.chunkSize) ?? Data()
            // An empty file has one empty chunk.
            guard !content.isEmpty || hashes.isEmpty else { break }
            hashes.append(Data(SHA256.hash(data: content)))
            size += content.count
            try output.write(contentsOf: seal(content, number: hashes.count))
        }
        try output.synchronize()
        return (hashes, size)
    }

    /// The hash of each chunk; `nil` when one can't be read.
    func hashes(chunks: Int) -> [Data]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hashes: [Data] = []
        for number in 1...chunks {
            guard let content = chunk(number, from: handle) else { return nil }
            hashes.append(Data(SHA256.hash(data: content)))
        }
        return hashes
    }
}
