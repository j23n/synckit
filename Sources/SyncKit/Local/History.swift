import Automerge
import Crypto
import CZlib
import Foundation

// What a stolen device with changed software could put into a document's
// history, and what is done about it (docs/FORMAT.md, "Histories").

/// How much a document may hold, or the changes in one object from the store.
/// Automerge packs repeated values, so that a change of 100 bytes can hold a
/// billion operations, which take hundreds of bytes of memory each.
struct HistoryLimit {
    /// Of operations, changes, and what those replace or build on.
    var entries: UInt64
    /// Before compression, with each name as often as it's used.
    var bytes: Int
    /// Of a document. As many as a deletion can name.
    var heads = Tombstone.mostHeads * Tombstone.most / 2

    /// For an edit made on this device.
    static let edited = HistoryLimit(entries: 1_000_000, bytes: 128_000_000)
    /// For what devices make together, which may be more.
    static let merged = HistoryLimit(entries: 2_000_000, bytes: 256_000_000)

    /// Every actor is a device's ID with 16 random bytes, or shorter.
    private static let longestActor = 32

    func check(_ encoded: Data) throws {
        var room = self
        try room.take(encoded)
    }

    /// Takes away what `encoded` holds, changes or a saved document. Throws
    /// when that's more than there is. What another device wrote goes through
    /// this before Automerge reads it.
    mutating func take(_ encoded: Data) throws {
        var chunks = ByteReader(encoded)
        while !chunks.isAtEnd {
            let chunk = try chunks.chunk()
            var content = chunk.content
            if chunk.type == .compressedChange { content = try Wire.decompressRaw(content, limit: bytes) }
            try take(bytes: content.count)
            var reader = ByteReader(content)
            if chunk.type == .document {
                // Counted so that the document's changes, each on its own,
                // never come to more entries. They may come to more bytes.
                let start = try reader.documentStart(longestActor: Self.longestActor)
                guard start.heads <= heads else { throw Wire.CompressionError.tooLarge }
                try take(entries: UInt64(max(start.actors, start.heads)))
                for columns in [start.changes, start.operations] {
                    let size = try take(columns, from: &reader)
                    try take(entries: size.rows)
                    try take(entries: size.members)
                }
            } else {
                let start = try reader.changeStart(longestActor: Self.longestActor), columns = try reader.columns()
                let size = try take(columns, from: &reader)
                try take(entries: max(1, UInt64(max(start.deps.count, start.others)), size.rows, size.members))
            }
        }
    }

    private mutating func take(entries count: UInt64) throws {
        guard count <= entries else { throw Wire.CompressionError.tooLarge }
        entries -= count
    }

    private mutating func take(bytes count: Int) throws {
        guard count <= bytes else { throw Wire.CompressionError.tooLarge }
        bytes -= count
    }

    /// Takes the bytes of these columns, and returns how many rows they have
    /// at most, and how many entries of other columns belong to those.
    private mutating func take(_ columns: [ByteReader.Column], from reader: inout ByteReader) throws -> (rows: UInt64, members: UInt64) {
        var rows: UInt64 = 0, members: UInt64 = 0
        for column in columns {
            var values = try reader.bytes(column.size)
            if column.isCompressed {
                values = try Wire.decompressRaw(values, limit: bytes)
                try take(bytes: values.count)
            }
            var rest = ByteReader(values)
            let size = try rest.size(of: column, limit: self)
            try take(bytes: size.text)
            (rows, members) = (max(rows, size.rows), max(members, size.members))
        }
        return (rows, members)
    }
}

extension Document {
    /// Throws unless every device can go on with this document: it loads
    /// again, no change in it waits for another, and each change after `known`
    /// builds on its actor's last one, numbers its operations from right after
    /// those it builds on, and increments nothing in a list. Automerge applies
    /// changes that break these rules, and a later edit, a merge, or loading
    /// the document again then fails for good, or stops the app. The document
    /// must also keep to `limit`.
    func requireSound(since known: Set<ChangeHash>, within limit: HistoryLimit = .merged) throws {
        // First, because this throws where saving would stop the app.
        var changes = ByteReader(try encodeChangesSince(heads: known)), read: [Data: ChangeNumbers] = [:]
        while !changes.isAtEnd {
            let change = try ChangeNumbers(changes.chunk())
            let deps = try change.deps.map { dep in
                if let numbers = read[dep] { return numbers }
                guard let hash = dep.heads()?.first, let known = self.change(hash: hash) else { throw SyncError.damaged("history") }
                var reader = ByteReader(known.bytes)
                let numbers = try ChangeNumbers(reader.chunk())
                read[dep] = numbers
                return numbers
            }
            guard change.number == 1 || deps.contains(where: { $0.actor == change.actor && $0.number == change.number - 1 }),
                  change.firstOperation == (deps.map(\.lastOperation).max() ?? 0) + 1, !change.incrementsInList else { throw SyncError.damaged("history") }
            read[change.hash] = change
        }
        let saved = save()
        try limit.check(saved)
        var rest = ByteReader(saved)
        // A change that waits is saved as a chunk of its own.
        guard try rest.chunk().type == .document, rest.isAtEnd, try Document(saved).heads() == heads() else { throw SyncError.damaged("document") }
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
    /// maps that both have. Leaves out what can't be read there, because a
    /// stolen device may have made it so.
    func takeOver(_ other: Document) throws { try takeOver(other, .ROOT, into: .ROOT, depth: 0) }

    private func takeOver(_ other: Document, _ source: ObjId, into target: ObjId, depth: Int) throws {
        for (key, value) in (try? other.mapEntries(obj: source)) ?? [] {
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
            try spliceText(obj: target, start: 0, delete: 0, value: (try? other.text(obj: source)) ?? "")
            for mark in (try? other.marks(obj: source)) ?? [] where Self.isCopied(mark.value) { try self.mark(obj: target, start: mark.start, end: mark.end, expand: .none, name: mark.name, value: mark.value) }
        case .List:
            var index: UInt64 = 0
            for value in (try? other.values(obj: source)) ?? [] {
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

/// The part of an encoded Automerge change that says which numbers it and its
/// operations have, and whether it increments a counter in a list (https://automerge.org/automerge-binary-format-spec).
private struct ChangeNumbers {
    let hash: Data
    let deps: [Data]
    let actor: Data
    let number: UInt64
    let firstOperation: UInt64
    /// One less than `firstOperation` for a change without operations.
    let lastOperation: UInt64
    private(set) var incrementsInList = false

    init(_ chunk: ByteReader.Chunk) throws {
        let content: Data
        switch chunk.type {
        case .change: content = chunk.content
        case .compressedChange: content = try Wire.decompressRaw(chunk.content)
        case .document: throw SyncError.damaged("change")
        }
        hash = Data(SHA256.hash(data: Data([ByteReader.ChunkType.change.rawValue]) + ByteReader.encode(UInt64(content.count)) + content))
        var reader = ByteReader(content)
        let head = try reader.changeStart()
        (deps, actor, number, firstOperation) = (head.deps, head.actor, head.number, head.firstOperation)
        let columns = try reader.columns()
        // Every operation has an action. It has a key unless it's in a list
        // or a text.
        var actions: [Run<UInt64>] = [], keys: [Run<Int>] = []
        for column in columns {
            var values = ByteReader(try reader.bytes(column.size))
            switch column.kind {
            case Self.actions: actions = try values.runs { try $0.number() }
            case Self.keys: keys = try values.runs { reader in
                let size = try reader.count()
                return try reader.bytes(size).count
            }
            default: break
            }
        }
        let count = actions.reduce(0) { $0 + $1.count }
        guard firstOperation > 0, firstOperation < 1 << 32, count < 1 << 32, actions.allSatisfy({ $0.value != nil }) else { throw SyncError.damaged("change") }
        lastOperation = firstOperation + count - 1
        var start: UInt64 = 0, place = 0, keyStart: UInt64 = 0
        for action in actions {
            // The runs of keys that this one of actions overlaps.
            let end = start + action.count, isIncrement = action.value == Self.increment
            while place < keys.count, keyStart < end {
                let keyEnd = keyStart + keys[place].count
                if isIncrement, keys[place].value == nil, keyEnd > start { incrementsInList = true }
                guard keyEnd <= end else { break }
                (keyStart, place) = (keyEnd, place + 1)
            }
            if isIncrement, place == keys.count, keyStart < end { incrementsInList = true }
            start = end
        }
    }

    private static let actions: UInt64 = 0x42, keys: UInt64 = 0x15, increment: UInt64 = 5
}

/// The same value several times. `nil` stands for none.
private struct Run<Value> {
    var count: UInt64
    var value: Value?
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

    struct Column {
        var kind: UInt64
        var size: Int
        var isCompressed: Bool { kind & 8 != 0 }
    }

    mutating func columns() throws -> [Column] { try (0..<count()).map { _ in Column(kind: try number(), size: try count()) } }

    struct ChangeStart {
        var deps: [Data]
        var actor: Data
        var number: UInt64
        var firstOperation: UInt64
        /// How many other actors it names.
        var others = 0
    }

    /// What comes before a change's columns.
    mutating func changeStart(longestActor: Int = .max) throws -> ChangeStart {
        let deps = try (0..<count()).map { _ in try bytes(32) }, actor = try self.actor(longestActor)
        var start = try ChangeStart(deps: deps, actor: actor, number: number(), firstOperation: number())
        _ = try number() // the time
        _ = try bytes(count()) // the message
        start.others = try count()
        for _ in 0..<start.others { _ = try self.actor(longestActor) }
        return start
    }

    /// What comes before a document's columns: how many actors and heads it
    /// has, and which columns its changes and its operations have.
    mutating func documentStart(longestActor: Int) throws -> (actors: Int, heads: Int, changes: [Column], operations: [Column]) {
        let actors = try count()
        for _ in 0..<actors { _ = try actor(longestActor) }
        let heads = try count()
        for _ in 0..<heads { _ = try bytes(32) }
        return try (actors, heads, columns(), columns())
    }

    private mutating func actor(_ longest: Int) throws -> Data {
        let size = try count()
        guard size <= longest else { throw SyncError.damaged("actor") }
        return try bytes(size)
    }

    /// How many values a column has. The lowest three bits of its kind say
    /// how it's encoded. A group's values are how many entries of other
    /// columns belong to each row: its members. `text` is how many bytes its
    /// texts have, each as often as it comes, because Automerge copies them.
    mutating func size(of column: Column, limit: HistoryLimit) throws -> (rows: UInt64, members: UInt64, text: Int) {
        enum Kind { static let group: UInt64 = 0, boolean: UInt64 = 4, text: UInt64 = 5, raw: UInt64 = 7 }
        let kind = column.kind & 7
        var rows: UInt64 = 0, members: UInt64 = 0, text: UInt64 = 0
        func add(_ count: UInt64, _ times: UInt64 = 1, to sum: inout UInt64, _ limit: UInt64) throws {
            let (product, isTooMuch) = count.multipliedReportingOverflow(by: times)
            guard !isTooMuch, product <= limit - sum else { throw Wire.CompressionError.tooLarge }
            sum += product
        }
        if kind == Kind.raw { return (0, 0, 0) }
        while !isAtEnd {
            // Turns of false and true, each with its length.
            if kind == Kind.boolean {
                try add(number(), to: &rows, limit.entries)
                continue
            }
            let run = try signedNumber()
            try add(run == 0 ? number() : run.magnitude, to: &rows, limit.entries)
            guard run != 0 else { continue }
            let times = run > 0 ? run.magnitude : 1
            for _ in 0..<(run > 0 ? 1 : run.magnitude) {
                if kind == Kind.text {
                    let size = try count()
                    _ = try bytes(size)
                    try add(UInt64(size), times, to: &text, UInt64(limit.bytes))
                } else {
                    let value = try number()
                    if kind == Kind.group { try add(value, times, to: &members, limit.entries) }
                }
            }
        }
        return (rows, members, Int(text))
    }

    /// Seven bits in each byte, the lowest first.
    mutating func number() throws -> UInt64 { try digits().value }

    mutating func signedNumber() throws -> Int64 {
        let (value, bits) = try digits()
        let isNegative = bits < 64 && value >> (bits - 1) & 1 == 1
        return Int64(bitPattern: isNegative ? value | ~0 << bits : value)
    }

    /// A column: how often the next value comes, less than zero for that many
    /// different ones, or zero for a number of operations without one.
    mutating func runs<Value>(_ next: (inout ByteReader) throws -> Value) throws -> [Run<Value>] {
        var result: [Run<Value>] = []
        while !isAtEnd {
            let run = try signedNumber()
            guard run.magnitude < 1 << 32 else { throw SyncError.damaged("change") }
            if run > 0 { result.append(Run(count: run.magnitude, value: try next(&self))) } else if run < 0 {
                for _ in 0..<run.magnitude { result.append(Run(count: 1, value: try next(&self))) }
            } else {
                let count = try number()
                guard count < 1 << 32 else { throw SyncError.damaged("change") }
                result.append(Run(count: count))
            }
        }
        return result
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
