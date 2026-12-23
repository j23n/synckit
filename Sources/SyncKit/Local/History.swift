import Automerge
import Crypto
import CZlib
import Foundation

// What a stolen device with changed software could put into a document's
// history, and what is done about it (docs/FORMAT.md, "Histories").

extension Document {
    /// Throws unless every device can go on with this document: it loads
    /// again, no change in it waits for another, and the operations of each
    /// change after `known` are numbered from right after those it builds on.
    /// Automerge applies changes that break these rules, and a later edit, or
    /// loading the document again, then fails for good.
    func requireSound(since known: Set<ChangeHash>) throws {
        let saved = save()
        var rest = ByteReader(saved)
        // A change that waits is saved as a chunk of its own.
        guard try rest.chunk().type == .document, rest.isAtEnd, try Document(saved).heads() == heads() else { throw SyncError.damaged("document") }
        var last: [Data: UInt64] = [:]
        func lastOperation(_ dep: Data) throws -> UInt64 {
            if let number = last[dep] { return number }
            guard let hash = dep.heads()?.first, let change = change(hash: hash) else { throw SyncError.damaged("history") }
            var reader = ByteReader(change.bytes)
            let number = try ChangeNumbers(reader.chunk()).lastOperation
            last[dep] = number
            return number
        }
        var changes = ByteReader(try encodeChangesSince(heads: known))
        while !changes.isAtEnd {
            let change = try ChangeNumbers(changes.chunk())
            guard change.firstOperation == (try change.deps.map(lastOperation).max() ?? 0) + 1 else { throw SyncError.damaged("operation number") }
            last[change.hash] = change.lastOperation
        }
    }

    /// Which of two documents that Automerge can't merge every device goes on
    /// with: the one that has the lowest hash that isn't in both. The answer
    /// doesn't depend on who asks or in which order.
    static func chosen(_ one: Document, _ other: Document) -> (chosen: Document, left: Document) {
        let hashes = Set(one.getHistory().map(\.debugDescription)), others = Set(other.getHistory().map(\.debugDescription))
        guard let lowest = hashes.symmetricDifference(others).min() else { return (one, other) }
        return hashes.contains(lowest) ? (one, other) : (other, one)
    }

    /// Adds a change that changes nothing, which gives the document a new head.
    func touch(at now: Date) throws {
        try put(obj: .ROOT, key: "-", value: .Null)
        try delete(obj: .ROOT, key: "-")
        commitWith(message: nil, timestamp: now)
    }

    /// Copies what `other` has under keys that this document lacks, also in
    /// maps that both have.
    func takeOver(_ other: Document) throws { try takeOver(other, .ROOT, into: .ROOT, depth: 0) }

    private func takeOver(_ other: Document, _ source: ObjId, into target: ObjId, depth: Int) throws {
        for (key, value) in try other.mapEntries(obj: source) {
            switch (value, try get(obj: target, key: key)) {
            case let (.Scalar(scalar), nil): if Self.isCopied(scalar) { try put(obj: target, key: key, value: scalar) }
            case let (.Object(object, type), nil):
                if depth < Self.deepestCopy { try fill(putObject(obj: target, key: key, ty: type), type, from: other, object, depth: depth + 1) }
            case let (.Object(object, .Map), .Object(own, .Map)?):
                if depth < Self.deepestCopy { try takeOver(other, object, into: own, depth: depth + 1) }
            default: break
            }
        }
    }

    private func fill(_ target: ObjId, _ type: ObjType, from other: Document, _ source: ObjId, depth: Int) throws {
        switch type {
        case .Map: try takeOver(other, source, into: target, depth: depth)
        case .Text:
            try spliceText(obj: target, start: 0, delete: 0, value: other.text(obj: source))
            for mark in try other.marks(obj: source) { try self.mark(obj: target, start: mark.start, end: mark.end, expand: .none, name: mark.name, value: mark.value) }
        case .List:
            var index: UInt64 = 0
            for value in try other.values(obj: source) {
                switch value {
                case let .Scalar(scalar):
                    guard Self.isCopied(scalar) else { continue }
                    try insert(obj: target, index: index, value: scalar)
                case let .Object(object, type):
                    guard depth < Self.deepestCopy else { continue }
                    try fill(insertObject(obj: target, index: index, ty: type), type, from: other, object, depth: depth + 1)
                }
                index += 1
            }
        }
    }

    /// Deeper ones could overflow the stack.
    private static let deepestCopy = 64

    /// The bindings stop the app at a time that doesn't fit into 64 bits of
    /// milliseconds.
    private static func isCopied(_ scalar: ScalarValue) -> Bool {
        if case .Timestamp(let date) = scalar { return abs(date.timeIntervalSince1970) < 1e15 }
        return true
    }
}

/// The part of an encoded Automerge change that says which numbers its
/// operations have (https://automerge.org/automerge-binary-format-spec).
private struct ChangeNumbers {
    let hash: Data
    let deps: [Data]
    let firstOperation: UInt64
    /// One less than `firstOperation` for a change without operations.
    let lastOperation: UInt64

    init(_ chunk: ByteReader.Chunk) throws {
        let content: Data
        switch chunk.type {
        case .change: content = chunk.content
        case .compressedChange: content = try Wire.decompressRaw(chunk.content)
        case .document: throw SyncError.damaged("change")
        }
        hash = Data(SHA256.hash(data: Data([ByteReader.ChunkType.change.rawValue]) + ByteReader.encode(UInt64(content.count)) + content))
        var reader = ByteReader(content)
        deps = try (0..<reader.count()).map { _ in try reader.bytes(32) }
        _ = try reader.bytes(reader.count()) // the actor
        _ = try reader.number() // the change's number
        firstOperation = try reader.number()
        _ = try reader.number() // the time
        _ = try reader.bytes(reader.count()) // the message
        for _ in 0..<(try reader.count()) { _ = try reader.bytes(reader.count()) } // the other actors
        let columns = try (0..<reader.count()).map { _ in (kind: try reader.number(), size: try reader.count()) }
        var count: UInt64 = 0
        for column in columns {
            var values = ByteReader(try reader.bytes(column.size))
            // Every operation has a value in the column of actions, which is
            // encoded in runs.
            while column.kind == Self.actions, !values.isAtEnd {
                let run = try values.signedNumber()
                if run > 0 { _ = try values.number() } else { for _ in 0..<run.magnitude { _ = try values.number() } }
                guard run != 0, run.magnitude < 1 << 32 else { throw SyncError.damaged("change") }
                count += run.magnitude
            }
        }
        guard firstOperation > 0, firstOperation < 1 << 32, count < 1 << 32 else { throw SyncError.damaged("change") }
        lastOperation = firstOperation + count - 1
    }

    private static let actions: UInt64 = 0x42
}

/// Reads Automerge's encoding.
private struct ByteReader {
    enum ChunkType: UInt8 { case document = 0, change, compressedChange }
    struct Chunk {
        var type: ChunkType
        var content: Data
    }

    private var rest: Data
    init(_ data: Data) { rest = data }

    var isAtEnd: Bool { rest.isEmpty }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count <= rest.count else { throw SyncError.damaged("change") }
        defer { rest = rest.dropFirst(count) }
        return Data(rest.prefix(count))
    }

    /// Seven bits in each byte, the lowest first.
    mutating func number() throws -> UInt64 { try digits().value }

    mutating func signedNumber() throws -> Int64 {
        let (value, bits) = try digits()
        let isNegative = bits < 64 && value >> (bits - 1) & 1 == 1
        return Int64(bitPattern: isNegative ? value | ~0 << bits : value)
    }

    mutating func count() throws -> Int {
        guard let count = Int(exactly: try number()), count <= rest.count else { throw SyncError.damaged("change") }
        return count
    }

    private mutating func digits() throws -> (value: UInt64, bits: UInt64) {
        var value: UInt64 = 0, bits: UInt64 = 0
        while true {
            guard bits < 70, let byte = rest.popFirst() else { throw SyncError.damaged("change") }
            value |= UInt64(byte & 127) << bits
            bits += 7
            if byte < 128 { return (value, bits) }
        }
    }

    /// The four bytes that every chunk starts with, a checksum, the type, and
    /// the length of what follows.
    mutating func chunk() throws -> Chunk {
        _ = try bytes(8)
        guard let type = ChunkType(rawValue: try bytes(1)[0]) else { throw SyncError.damaged("change") }
        return Chunk(type: type, content: try bytes(count()))
    }

    static func encode(_ value: UInt64) -> Data {
        var value = value, result = Data()
        while value > 127 {
            result.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        result.append(UInt8(value))
        return result
    }
}
