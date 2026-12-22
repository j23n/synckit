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
        return try write { try input.read(upToCount: BlobReference.chunkSize) ?? Data() }
    }

    /// The same for content in memory.
    func write(_ content: Data) throws -> (hashes: [Data], size: Int) {
        var rest = content[...]
        return try write {
            defer { rest = rest.dropFirst(BlobReference.chunkSize) }
            return Data(rest.prefix(BlobReference.chunkSize))
        }
    }

    /// `next` returns the next chunk, and an empty one at the end.
    private func write(_ next: () throws -> Data) throws -> (hashes: [Data], size: Int) {
        try Data().write(to: url, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var hashes: [Data] = [], size = 0
        // Foundation holds on to each chunk until the pool drains.
        while try releasing({
            let content = try next()
            // An empty file has one empty chunk.
            guard !content.isEmpty || hashes.isEmpty else { return false }
            hashes.append(Data(SHA256.hash(data: content)))
            size += content.count
            try output.write(contentsOf: seal(content, number: hashes.count))
            return true
        }) {}
        try syncToDisk(url)
        return (hashes, size)
    }

    /// The hash of each of the first `count` chunks, up to one that can't be
    /// read.
    func hashes(upTo count: Int) throws -> [Data] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hashes: [Data] = []
        while hashes.count < count, releasing({
            guard let content = chunk(hashes.count + 1, from: handle) else { return false }
            hashes.append(Data(SHA256.hash(data: content)))
            return true
        }) {}
        return hashes
    }
}
