import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// The rules for a document's history (docs/FORMAT.md, "Histories").
@Suite struct HistoryTests {
    private static let kinds = 0..<9

    /// One random edit of the kinds that apps make.
    private func edit(_ document: Document, _ random: inout Seeded) throws {
        func object(_ key: String, _ type: ObjType) throws -> ObjId {
            if case .Object(let object, _)? = try document.get(obj: .ROOT, key: key) { return object }
            return try document.putObject(obj: .ROOT, key: key, ty: type)
        }
        let key = "k\(Int.random(in: 0..<4, using: &random))", number = Int.random(in: 0..<100, using: &random)
        switch Self.kinds.randomElement(using: &random) ?? 0 {
        case 0: try document.put(obj: .ROOT, key: key, value: .String(String(repeating: "\(number)", count: number)))
        case 1: try document.delete(obj: .ROOT, key: key)
        case 2: try document.put(obj: object("map", .Map), key: key, value: .Timestamp(Date(timeIntervalSince1970: Double(number))))
        case 3: try document.insert(obj: object("list", .List), index: 0, value: .Bytes(Data(count: number)))
        case 4: _ = try document.insertObject(obj: object("list", .List), index: 0, ty: .Map)
        case 5:
            let text = try object("text", .Text)
            try document.spliceText(obj: text, start: 0, delete: Int64(min(3, document.length(obj: text))), value: "some text \(number) 👋🏽")
            try document.mark(obj: text, start: 0, end: 4, expand: .both, name: key, value: .Boolean(true))
        case 6:
            let text = try object("text", .Text)
            try document.updateText(obj: text, value: document.text(obj: text) + "\(number)")
        case 7: try document.put(obj: object("map", .Map), key: "counter", value: .Counter(3))
        default: if case .Scalar(.Counter)? = try document.get(obj: object("map", .Map), key: "counter") { try document.increment(obj: object("map", .Map), key: "counter", by: 2) }
        }
    }

    /// What honest devices write always passes, however they edit and merge.
    @Test(arguments: 0..<20) func whatDevicesWriteIsSound(seed: Int) throws {
        var random = Seeded(seed + 1), known: [Set<ChangeHash>] = [[], [], []]
        var documents = [Document(), Document(), Document()]
        for _ in 0..<60 {
            let index = Int.random(in: 0..<3, using: &random), document = documents[index]
            if Int.random(in: 0..<3, using: &random) == 0 {
                try document.merge(other: documents[(index + Int.random(in: 1...2, using: &random)) % 3])
            } else {
                for _ in 0..<Int.random(in: 1...20, using: &random) { try edit(document, &random) }
                document.commitWith(message: Bool.random(using: &random) ? "m" : nil, timestamp: Date())
            }
            try document.requireSound(since: known[index])
            try document.requireSound(since: [])
            known[index] = document.heads()
            if Bool.random(using: &random) { documents[index] = try Document(document.save()) }
        }
    }

    /// A change that numbers its operations from anywhere else is refused, so
    /// that nobody can use the numbers up.
    @Test(arguments: [(3, 4), (3, 2), (3, 100), (3, 1 << 31), (3, (1 << 32) - 3)] as [(UInt64, UInt64)])
    func aGapInTheNumbersIsRefused(right: UInt64, wrong: UInt64) throws {
        let base = Document()
        for key in ["a", "b"] { try base.put(obj: .ROOT, key: key, value: .Int(1)) }
        base.commitWith(message: nil, timestamp: Date())
        let next = base.fork()
        try next.put(obj: .ROOT, key: "c", value: .Int(1))
        next.commitWith(message: nil, timestamp: Date())
        let change = try next.encodeChangesSince(heads: base.heads())
        for (number, isSound) in [(right, true), (wrong, false)] {
            let copy = base.fork()
            try? copy.applyEncodedChanges(encoded: forged(change, startOp: number))
            guard copy.heads() != base.heads() else { #expect(!isSound); continue }
            #expect((try? copy.requireSound(since: base.heads())) != nil || !isSound)
            if !isSound { #expect(throws: (any Error).self) { try copy.requireSound(since: base.heads()) } }
        }
    }

    /// Which operations are in a list is worked out from two columns of a
    /// change, each in runs of its own.
    @Test(arguments: 0..<40) func incrementsInListsAreFound(seed: Int) throws {
        var random = Seeded(seed + 1), isInList = false
        let document = Document(), list = try document.putObject(obj: .ROOT, key: "list", ty: .List)
        try document.insert(obj: list, index: 0, value: .Counter(1))
        try document.put(obj: .ROOT, key: "map", value: .Counter(1))
        document.commitWith(message: nil, timestamp: Date())
        try document.requireSound(since: [])
        let known = document.heads()
        for _ in 0..<Int.random(in: 1...6, using: &random) {
            let kind = [0, 1, 2, 2, 3].randomElement(using: &random) ?? 0
            for _ in 0..<Int.random(in: 1...3, using: &random) {
                switch kind {
                case 0: try document.insert(obj: list, index: 1, value: .Int(1))
                case 1: try document.put(obj: .ROOT, key: "k\(Int.random(in: 0..<3, using: &random))", value: .Int(1))
                case 2: try document.increment(obj: .ROOT, key: "map", by: 1)
                default:
                    guard seed % 2 == 0 else { continue }
                    try document.increment(obj: list, index: 0, by: 1)
                    isInList = true
                }
            }
        }
        document.commitWith(message: nil, timestamp: Date())
        if isInList { #expect(throws: (any Error).self) { try document.requireSound(since: known) } } else { try document.requireSound(since: known) }
    }

    /// Everything that a few bytes can hold very often is counted, in changes
    /// and in saved documents.
    @Test(arguments: ["puts", "text", "deletions", "replaced", "changes", "marks"]) func whatPacksWellIsCounted(kind: String) throws {
        let document = Document(), most = 2000
        for number in 0...most {
            switch kind {
            case "text" where number == 0, "deletions" where number == 0, "marks" where number == 0:
                let text = try document.putObject(obj: .ROOT, key: "t", ty: .Text)
                if kind != "marks" { try document.spliceText(obj: text, start: 0, delete: 0, value: String(repeating: "a", count: kind == "text" ? most : most / 2 + 1)) }
            case "text": break
            case "deletions":
                guard number <= most / 2, case .Object(let text, _)? = try document.get(obj: .ROOT, key: "t") else { continue }
                try document.spliceText(obj: text, start: 0, delete: 1, value: "")
            case "marks":
                guard number <= most / 2, case .Object(let text, _)? = try document.get(obj: .ROOT, key: "t") else { continue }
                try document.spliceText(obj: text, start: 0, delete: 0, value: "a")
                try document.mark(obj: text, start: 0, end: 1, expand: .none, name: "m", value: .Null)
            case "changes":
                try document.put(obj: .ROOT, key: "a", value: .Int(Int64(number)))
                document.commitWith(message: nil, timestamp: Date(timeIntervalSince1970: 0))
            default: try document.put(obj: .ROOT, key: kind == "puts" ? "a\(number)" : "a", value: .Int(Int64(number)))
            }
        }
        document.commitWith(message: nil, timestamp: Date(timeIntervalSince1970: 0))
        for encoded in [try document.encodeChangesSince(heads: []), document.save()] {
            try HistoryLimit(entries: 5 * UInt64(most), bytes: 1 << 20).check(encoded)
            let limit = HistoryLimit(entries: UInt64(most) / 2, bytes: 1 << 20)
            #expect(throws: Wire.CompressionError.self) { try limit.check(encoded) }
        }
    }

    /// A name counts as often as it's used, because Automerge copies it. So
    /// does whatever comes without any operation.
    @Test func whatRepeatsIsCounted() throws {
        let document = Document()
        for number in 0..<100 { try document.put(obj: .ROOT, key: String(repeating: "k", count: 1000), value: .Int(Int64(number))) }
        document.commitWith(message: nil, timestamp: Date())
        for encoded in [try document.encodeChangesSince(heads: []), document.save()] {
            try HistoryLimit(entries: 1000, bytes: 103_000).check(encoded)
            #expect(throws: Wire.CompressionError.self) { try HistoryLimit(entries: 1000, bytes: 99_000).check(encoded) }
        }
        func change(actor: Data, others: Int) -> Data {
            ForgedChangeTests.fixed(Data([0]) + uleb(UInt64(actor.count)) + actor + [1, 1, 0, 0] + uleb(UInt64(others)) + Data(count: others) + [0])
        }
        let empty = change(actor: Data([7]), others: 0), limit = HistoryLimit(entries: 100, bytes: 1_000_000)
        for (count, others, fits) in [(100, 0, true), (101, 0, false), (1, 100, true), (1, 101, false)] {
            let encoded = (0..<count).reduce(into: Data()) { all, _ in all += others == 0 ? empty : change(actor: Data([7]), others: others) }
            #expect(((try? limit.check(encoded)) != nil) == fits, "\(count) changes, \(others) actors")
        }
        try limit.check(change(actor: Data(count: 32), others: 0))
        #expect(throws: (any Error).self) { try limit.check(change(actor: Data(count: 33), others: 0)) }
    }

    /// Each change on its own never comes to more than the saved document, so
    /// what fits into a snapshot fits into a log.
    @Test(arguments: 0..<20) func changesAreNoMoreThanTheirDocument(seed: Int) throws {
        var random = Seeded(seed + 100)
        let documents = [Document(), Document()]
        for _ in 0..<60 {
            for document in documents {
                for _ in 0..<Int.random(in: 1...4, using: &random) { try edit(document, &random) }
                document.commitWith(message: nil, timestamp: Date())
            }
            if Int.random(in: 0..<5, using: &random) == 0 { try documents[0].merge(other: documents[1]) }
        }
        func entries(_ encoded: Data) throws -> UInt64 {
            var room = HistoryLimit.merged
            try room.take(encoded)
            return HistoryLimit.merged.entries - room.entries
        }
        #expect(try entries(documents[0].encodeChangesSince(heads: [])) <= entries(documents[0].save()))
    }

    /// Before compression, also of single columns.
    @Test func whatCompressesWellIsCounted() throws {
        let document = Document()
        try document.put(obj: .ROOT, key: "a", value: .Bytes(Data(count: 100_000)))
        document.commitWith(message: nil, timestamp: Date())
        for encoded in [try document.encodeChangesSince(heads: []), document.save()] {
            #expect(encoded.count < 1000)
            try HistoryLimit(entries: 3, bytes: 101_000).check(encoded)
            #expect(throws: Wire.CompressionError.self) { try HistoryLimit(entries: 3, bytes: 99_000).check(encoded) }
        }
    }

    /// Two documents that Automerge can't merge: every device picks the same
    /// one, and what only the other one has comes along.
    @Test func whatOnlyOneHasComesAlong() throws {
        let actor = ActorId()
        func document(_ name: String) throws -> Document {
            let document = Document()
            document.actor = actor
            try document.put(obj: .ROOT, key: "name", value: .String(name))
            document.commitWith(message: nil, timestamp: Date())
            let both = try document.putObject(obj: .ROOT, key: "both", ty: .Map), list = try document.putObject(obj: .ROOT, key: "list" + name, ty: .List)
            try document.put(obj: both, key: name, value: .Counter(2))
            try document.insert(obj: list, index: 0, value: .Boolean(true))
            let text = try document.insertObject(obj: list, index: 1, ty: .Text), map = try document.insertObject(obj: list, index: 2, ty: .Map)
            try document.spliceText(obj: text, start: 0, delete: 0, value: "He👋🏽llo")
            try document.mark(obj: text, start: 1, end: 4, expand: .both, name: "bold", value: .Boolean(true))
            try document.put(obj: map, key: "k", value: .Null)
            document.commitWith(message: nil, timestamp: Date())
            return document
        }
        let one = try document("One"), two = try document("Two")
        var entities = [StoredEntity(id: entityID("doc:a"), document: one.fork()), StoredEntity(id: entityID("doc:a"), document: two.fork())]
        var merged: [Bool] = []
        merged.append(!entities[0].merge(two, by: UUID().uuidString.lowercased(), at: Date(), limit: 1_000_000))
        merged.append(!entities[1].merge(one, by: UUID().uuidString.lowercased(), at: Date(), limit: 1_000_000))
        let texts = entities.map { render(.ROOT, .Map, $0.document) }
        #expect(texts[0] == texts[1])
        for name in ["One", "Two"] {
            #expect(texts[0].contains("list\(name):[Boolean(true),\"He👋🏽llo\",{k:Null()}]"), "\(texts[0])")
            #expect(texts[0].contains("\(name):Counter(2)"))
        }
        for entity in entities { try entity.document.requireSound(since: []) }
        let other = entities[1].document
        merged.append(entities[0].merge(other, by: UUID().uuidString.lowercased(), at: Date(), limit: 1_000_000))
        #expect(merged == [true, true, true])
        #expect(render(.ROOT, .Map, entities[0].document) == texts[0])
    }
}

/// Which tombstones an entity keeps (docs/FORMAT.md, "Deleting").
@Suite struct TombstoneTests {
    @Test func onlyTheNewestAndThoseThatHoldAHeadStay() throws {
        let device = UUID().uuidString.lowercased(), document = Document()
        for name in ["a", "b"] {
            let copy = Document()
            try copy.put(obj: .ROOT, key: name, value: .Int(1))
            copy.commitWith(message: nil, timestamp: Date())
            try document.merge(other: copy)
        }
        var entity = StoredEntity(id: entityID("doc:a"), document: document)
        // Deleted long ago, by two people who had seen half each.
        let real = document.heads().enumerated().map { Tombstone(heads: Set([$1]).raw(), at: Date(timeIntervalSince1970: Double($0)), device: device) }
        entity.add(real, sent: false)
        let fake = (0..<100).map { Tombstone(heads: Data(repeating: UInt8($0), count: 32), at: Date(timeIntervalSince1970: 1000 + Double($0)), device: device) }
        for tombstone in fake.shuffled() {
            entity.add([tombstone], sent: true)
            entity.dropSurplusMarks()
        }
        #expect(entity.isDead)
        #expect(Set(entity.marks.map(\.tombstone)) == Set(real + fake.suffix(Tombstone.most - 2)))
        #expect(entity.isUnsent)
        let marks = entity.marks
        entity.add(fake, sent: true)
        entity.dropSurplusMarks()
        #expect(entity.marks == marks)
    }

    @Test func aDocumentWithManyHeadsCanBeDeleted() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        try await mac.engine.edit(entityID("doc:a")) { document in
            let copies = (0..<Tombstone.mostHeads + 1).map { _ in document.fork() }
            for copy in copies {
                try copy.put(obj: .ROOT, key: "a", value: .Int(1))
                copy.commitWith(message: nil, timestamp: Date())
                try document.merge(other: copy)
            }
        }
        try await vault.settle(devices)
        try await mac.engine.delete(entityID("doc:a"))
        try await vault.settle(devices)
        #expect(try await phone.sync().rejected.isEmpty)
        #expect(try await !phone.engine.entities().contains(entityID("doc:a")))
    }
}
