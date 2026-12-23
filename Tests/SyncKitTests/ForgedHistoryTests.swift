import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// Histories that Automerge applies but can't go on with, and that would stop
/// the app.
@Suite struct ForgedHistoryTests {
    static func uuid() -> String { UUID().uuidString.lowercased() }

    /// c1, and two changes on it by one actor, the second of them numbered 3
    /// or as given.
    static func overlapping(_ actor: Automerge.ActorId, seq: UInt64 = 3) throws -> (c1: Data, c2: Data, c3: Data) {
        let base = Document()
        base.actor = actor
        try base.put(obj: .ROOT, key: "a", value: .Int(1))
        base.commitWith(message: nil, timestamp: Date(timeIntervalSince1970: 1))
        let one = base.fork(), two = base.fork()
        one.actor = actor; two.actor = actor
        try one.put(obj: .ROOT, key: "b", value: .String("one"))
        one.commitWith(message: nil, timestamp: Date(timeIntervalSince1970: 1))
        try two.put(obj: .ROOT, key: "c", value: .String("two"))
        two.commitWith(message: nil, timestamp: Date(timeIntervalSince1970: 1))
        return (base.encodeNewChanges(), try one.encodeChangesSince(heads: base.heads()), forged(try two.encodeChangesSince(heads: base.heads()), seq: seq))
    }

    /// A stolen device writes two changes of its own whose operations have the
    /// same names.
    @Test func overlappingOperationsStopNoApp() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        let (c1, c2, c3) = try Self.overlapping(SyncEngine.newActor(thief.id))
        let copy = Document()
        try copy.applyEncodedChanges(encoded: c1 + c2 + c3)
        try await thief.write("log/\(thief.id)/\(last + 1)/\(Self.uuid())",
                              LogBody(after: after, operations: [Operation(entity: "person:ada", changes: c1 + c2 + c3, heads: copy.heads().raw())]))
        let report = try await mac.sync()
        #expect(report.rejected.count == 1)
        #expect(try await mac.value("person:ada", "name") == "Ada")
        try await mac.engine.remove(thief.id)
        #expect(try await mac.sync().rejected.isEmpty)
    }

    /// Sound by every rule: change 3 of an actor that doesn't build on its
    /// change 2.
    static func unchained(_ actor: Automerge.ActorId, _ attempt: Int) throws -> Document {
        let date = Date(timeIntervalSince1970: 1), base = Document()
        base.actor = actor
        try base.put(obj: .ROOT, key: "a", value: .Int(1))
        base.commitWith(message: nil, timestamp: date)
        let side = base.fork()
        for key in ["x", "y", "z"] { try side.put(obj: .ROOT, key: key, value: .Int(Int64(attempt))) }
        side.commitWith(message: nil, timestamp: date)
        let three = side.fork(), document = base.fork()
        document.actor = actor
        try document.put(obj: .ROOT, key: "b", value: .String("one"))
        document.commitWith(message: nil, timestamp: date)
        three.actor = actor
        try three.put(obj: .ROOT, key: "c", value: .String("two \(attempt)"))
        three.commitWith(message: nil, timestamp: date)
        try document.applyEncodedChanges(encoded: side.encodeChangesSince(heads: base.heads()))
        try document.applyEncodedChanges(encoded: forged(three.encodeChangesSince(heads: side.heads()), seq: 3))
        return document
    }

    /// The same, as one device passes it to another in a snapshot.
    @Test func unchainedChangesStopNoApp() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let thief = try await Thief(phone, vault)
        var covers = await phone.engine.state.applied
        covers[thief.id, default: 0] += 1
        var parts: [SnapshotEntity] = []
        for attempt in 0..<20 {
            let document = try Self.unchained(SyncEngine.newActor(thief.id), attempt)
            parts.append(SnapshotEntity(entity: "doc:\(attempt)", document: document.save()))
        }
        let snapshot = "snap/\(thief.id)/\(Self.uuid())"
        try await thief.write(snapshot + "/1", SnapshotPart(entities: parts))
        try await thief.write(snapshot + "/index", SnapshotIndex(covers: covers, tags: [:], at: Date(), parts: 1, dropped: [], erased: Data()))
        _ = try await mac.sync()
        #expect(try await mac.value("person:ada", "name") == "Ada")
    }

    /// Two documents that clash, each with something that takeOver copies.
    static func clash(_ fill: (Document) throws -> Void) throws -> [Document] {
        let actor = SyncEngine.newActor(uuid())
        return try ["one", "two"].map { name in
            let document = Document()
            document.actor = actor
            try document.put(obj: .ROOT, key: "name", value: .String(name))
            _ = try document.putObject(obj: .ROOT, key: name, ty: .Map)
            try fill(document)
            document.commitWith(message: nil, timestamp: Date(timeIntervalSince1970: 1))
            try document.requireSound(since: [])
            return document
        }
    }

    /// Turns the highest whole number in a change into a time.
    static func timed(_ change: Data) throws -> Data {
        var bytes = [UInt8](change)
        precondition(bytes[8] == 1)
        let at = try #require((9..<bytes.count - 1).first { bytes[$0] == 0xa4 && bytes[$0 + 1] == 0x01 })
        bytes[at] = 0xa9
        var start = 9
        while bytes[start] > 127 { start += 1 }
        return ForgedChangeTests.fixed(Data(bytes[(start + 1)...]))
    }

    static func marked() throws -> [Document] {
        try clash { document in
            let text = try document.putObject(obj: .ROOT, key: "t" + (document.keys(obj: .ROOT).contains("one") ? "1" : "2"), ty: .Text)
            try document.spliceText(obj: text, start: 0, delete: 0, value: "Hello")
            try document.mark(obj: text, start: 1, end: 3, expand: .both, name: "m", value: .Int(Int64.max))
        }.map { document in
            let result = Document()
            try result.applyEncodedChanges(encoded: timed(document.encodeChangesSince(heads: [])))
            try result.requireSound(since: [])
            return result
        }
    }

    /// Two clashing documents with a mark whose value is a time that the
    /// bindings can't write.
    @Test func aHugeTimeInAMarkStopsNoApp() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        for (index, document) in try Self.marked().enumerated() {
            try await thief.write("log/\(thief.id)/\(last + 1 + index)/\(Self.uuid())",
                                  LogBody(after: after, operations: [Operation(entity: "doc:x", changes: document.encodeChangesSince(heads: []), heads: document.heads().raw())]))
        }
        _ = try await mac.sync()
        #expect(try await mac.value("person:ada", "name") == "Ada")
    }

    /// A sound document, by every rule, with a list entry that can't be
    /// copied, and one that it clashes with.
    @Test func aDocumentThatCantBeCopiedDoesntSplitTheVault() async throws {
        let bad = Document(), hex = "856f4a8355894a35016500100ee13f8ec087c9192de4eaee7092637801010100000c01040204110413071505340442075606570370057102730200010400000104010002030000017c0002017f7f016c0004010201017f0202017e06007b001418140003030203007e01007f007f03"
        try bad.applyEncodedChanges(encoded: Data(stride(from: 0, to: hex.count, by: 2).map { at in
            UInt8(hex.dropFirst(at).prefix(2), radix: 16) ?? 0
        }))
        try bad.requireSound(since: [])
        let head = try #require(bad.heads().first), change = try #require(bad.change(hash: head))
        var good = Document(), attempt = 0
        repeat {
            good = Document()
            good.actor = change.actorId
            try good.put(obj: .ROOT, key: "good", value: .Int(Int64(attempt)))
            good.commitWith(message: nil, timestamp: Date(timeIntervalSince1970: 1))
            attempt += 1
        } while (good.heads().first?.debugDescription ?? "") > (bad.heads().first?.debugDescription ?? "")

        let vault = TestVault(), mac = try await vault.first(), store = ViewStore(vault.store), pad = try TestDevice("iPad", store, vault.clock), phone = try vault.device("iPhone")
        try await vault.pair(pad, via: mac)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, pad, phone])
        let thief = try await Thief(phone, vault)
        var covers = await phone.engine.state.applied
        covers[thief.id, default: 0] += 1
        for (device, document) in [(mac, bad), (pad, good)] {
            let snapshot = "snap/\(thief.id)/\(Self.uuid())"
            try await thief.write(snapshot + "/1", SnapshotPart(entities: [.init(entity: "doc:a", document: document.save())]))
            try await thief.write(snapshot + "/index", SnapshotIndex(covers: covers, tags: [:], at: Date(), parts: 1, dropped: [], erased: Data()))
            #expect(try await device.sync().rejected.isEmpty)
            for name in try await thief.store.list("snap/\(thief.id)/") { try await thief.store.delete(name) }
        }
        try await mac.engine.remove(thief.id)
        for device in [mac, pad] { try await device.set("doc:a", device.name, "x"); try await device.sync() }
        for device in [mac, pad] { try await device.set("person:ada", device.name, "x") }
        for _ in 0..<20 { try await vault.settle([mac, pad], rounds: 1); vault.clock.advance(days: 1.5) }
        for device in [mac, pad] {
            #expect(try await device.sync().rejected.isEmpty, "\(device.name)")
            for name in ["Mac", "iPad"] { #expect(try await device.value("person:ada", name) == "x", "\(device.name) \(name)") }
        }
    }

    /// The others would refuse an edit of more than 256 MB, also when it packs
    /// well.
    @Test func aHugeEditFails() async throws {
        let mac = try await TestVault().first(), id = entityID("person:ada")
        await #expect(throws: SyncError.tooLarge(id)) {
            try await mac.engine.edit(id) { try $0.put(obj: .ROOT, key: "a", value: .Bytes(Data(count: 257_000_000))) }
        }
        #expect(try await mac.value("person:ada", "name") == "Ada")
        try await mac.sync()
    }

    /// Automerge can't load a list with something inserted after a counter
    /// that was incremented, so nobody can increment one there.
    @Test func aCounterInAListCantBeIncremented() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let id = entityID("doc:a")
        @Sendable func list(_ document: Document) throws -> ObjId {
            guard case .Object(let list, _)? = try document.get(obj: .ROOT, key: "l") else { throw SyncError.damaged("list") }
            return list
        }
        try await mac.engine.edit(id) { document in
            let list = try document.putObject(obj: .ROOT, key: "l", ty: .List)
            try document.insert(obj: list, index: 0, value: .Counter(3))
            try document.put(obj: .ROOT, key: "count", value: .Counter(3))
            try document.increment(obj: .ROOT, key: "count", by: 1)
        }
        try await vault.settle(devices)
        await #expect(throws: SyncError.unsound(id)) { try await mac.engine.edit(id) { try $0.increment(obj: list($0), index: 0, by: 2) } }

        // A stolen device does it all the same.
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        let document = try #require(await phone.engine.read(id) { $0.fork() }), known = document.heads()
        try document.increment(obj: list(document), index: 0, by: 2)
        document.commitWith(message: nil, timestamp: vault.clock.now)
        try await thief.write("log/\(thief.id)/\(last + 1)/\(Self.uuid())",
                              LogBody(after: after, operations: [Operation(entity: "doc:a", changes: document.encodeChangesSince(heads: known), heads: document.heads().raw())]))
        try await pad.sync()
        for device in [mac, pad] { try await device.engine.edit(id) { try $0.insert(obj: list($0), index: 1, value: .String(device.name)) } }
        try await mac.engine.remove(thief.id)
        try await vault.settle([mac, pad])
        for device in [mac, pad] {
            #expect(try await device.sync().rejected.isEmpty)
            #expect(try await device.engine.read(id) { try $0.length(obj: list($0)) } == 3)
        }
        try await expectSame([mac, pad])
    }

    /// `count` puts under one key, in less than 100 bytes.
    static func packed(_ count: UInt64, by actor: Automerge.ActorId) throws -> Data {
        func signed(_ value: UInt64) -> Data {
            var value = value, result = Data()
            while true {
                let byte = UInt8(value & 127)
                value >>= 7
                if value == 0, byte & 64 == 0 { return result + [byte] }
                result.append(byte | 128)
            }
        }
        let run = signed(count), name = try #require(Data(hex: actor.description))
        let columns: [(UInt64, Data)] = [(0x15, run + [1, 97]), (0x34, uleb(count)), (0x42, run + [1]), (0x56, run + [0]), (0x70, run + [0])]
        var content = Data([0]) + uleb(UInt64(name.count)) + name + [1, 1, 0, 0, 0, UInt8(columns.count)]
        for (kind, data) in columns { content += uleb(kind) + uleb(UInt64(data.count)) }
        for (_, data) in columns { content += data }
        return ForgedChangeTests.fixed(content)
    }

    /// Automerge would take gigabytes for these few bytes.
    @Test func aPackedChangeIsRefused() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let small = Document()
        try small.applyEncodedChanges(encoded: Self.packed(1000, by: ActorId()))
        try small.requireSound(since: [])
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        let log = "log/\(thief.id)/\(last + 1)/\(Self.uuid())"
        try await thief.write(log, LogBody(after: after, operations: [Operation(entity: "person:ada", changes: Self.packed(4_000_000_000, by: SyncEngine.newActor(thief.id)))]))
        #expect(try await mac.sync().rejected == [log])
        try await mac.set("person:ada", "x", "1")
        #expect(try await mac.value("person:ada", "name") == "Ada")
    }

    /// The device that adds too much is told, not the others. What it has can
    /// still be deleted.
    @Test func anEditWithTooManyOperationsFails() async throws {
        let mac = try await TestVault().first(), id = entityID("person:ada")
        @Sendable func add(_ count: Int, to document: Document) throws {
            let text = try document.putObject(obj: .ROOT, key: "t\(count)", ty: .Text)
            try document.spliceText(obj: text, start: 0, delete: 0, value: String(repeating: "a", count: count))
        }
        try await mac.engine.edit(id) { try add(990_000, to: $0) }
        await #expect(throws: SyncError.tooLarge(id)) { try await mac.engine.edit(id) { try add(20_000, to: $0) } }
        try await mac.set("person:ada", "x", "1")
        try await mac.engine.delete(id)
        #expect(try await mac.contents()["person:ada"] == nil)
    }

    /// Two devices got clashing histories with the same key. One edits it, and
    /// the other has the chosen history already.
    @Test(arguments: 0..<6) func anEditAfterAClashReachesTheOtherDevice(seed: Int) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "iPhone"), honest = Array(devices[0..<2]), phone = devices[2]
        let thief = try await Thief(phone, vault), actor = SyncEngine.newActor(thief.id)
        var covers = await phone.engine.state.applied
        covers[thief.id, default: 0] += 1
        for (index, device) in honest.enumerated() {
            let document = Document()
            document.actor = actor
            try document.put(obj: .ROOT, key: "k", value: .String("\(seed) \(index)"))
            document.commitWith(message: nil, timestamp: vault.clock.now)
            let snapshot = "snap/\(thief.id)/\(Self.uuid())"
            try await thief.write(snapshot + "/1", SnapshotPart(entities: [.init(entity: "doc:a", document: document.save())]))
            try await thief.write(snapshot + "/index", SnapshotIndex(covers: covers, tags: [:], at: Date(), parts: 1, dropped: [], erased: Data()))
            try await device.sync()
            for name in try await thief.store.list("snap/\(thief.id)/") { try await thief.store.delete(name) }
        }
        try await honest[0].engine.remove(thief.id)
        for device in honest { try await device.sync() }
        try await honest[seed % 2].set("doc:a", "k", "edited")
        for _ in 0..<20 { try await vault.settle(honest, rounds: 1); vault.clock.advance(days: 1.5) }
        try await expectSame(honest)
        // They don't go on sending it to each other.
        let writes = vault.store.names("log").count
        for _ in 0..<3 { try await vault.settle(honest, rounds: 1) }
        #expect(vault.store.names("log").count == writes)
    }

    /// A stolen device's snapshot has a clashing document in its first part and
    /// junk in its second, so it's never finished and is read in every sync.
    @Test func aSnapshotThatNeverEndsIsAnsweredOnce() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "iPhone"), honest = Array(devices[0..<2]), phone = devices[2]
        let thief = try await Thief(phone, vault), actor = SyncEngine.newActor(thief.id)
        var covers = await phone.engine.state.applied
        covers[thief.id, default: 0] += 1
        func document(_ text: String) throws -> Data {
            let document = Document()
            document.actor = actor
            try document.put(obj: .ROOT, key: "k", value: .String(text))
            document.commitWith(message: nil, timestamp: vault.clock.now)
            return document.save()
        }
        for text in ["one", "two"] {
            let snapshot = "snap/\(thief.id)/\(Self.uuid())"
            try await thief.write(snapshot + "/1", SnapshotPart(entities: [.init(entity: "doc:a", document: document(text))]))
            try await thief.write(snapshot + "/2", SnapshotPart(entities: [.init(entity: "doc:b", document: Data([1]))]))
            try await thief.write(snapshot + "/index", SnapshotIndex(covers: covers, tags: [:], at: Date(), parts: 2, dropped: [], erased: Data()))
        }
        var counts: [Int] = [], changed: [Int] = []
        for _ in 0..<20 {
            var news = 0
            for device in honest { news += try await device.sync().changed.count }
            changed.append(news)
            counts.append(vault.store.names("log").count)
        }
        #expect(counts[8] == counts[19], "\(counts)")
        #expect(changed.last == 0, "\(changed)")
    }

    /// One log with changes to several entities. Each would do, but not all.
    @Test func aLogWithTooMuchIsRefused() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        await mac.engine.limitHistories(edited: 1000)
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        for (count, isRefused) in [(2, true), (1, false)] {
            let log = "log/\(thief.id)/\(last + 1)/\(Self.uuid())"
            try await thief.write(log, LogBody(after: after, operations: (0..<count).map { .init(entity: "doc:\($0)", changes: try Self.packed(1500, by: SyncEngine.newActor(thief.id))) }))
            #expect(try await mac.sync().rejected == (isRefused ? [log] : []))
            try await thief.store.delete(log)
        }
    }

    /// What an honest device writes at once is split, so that others take it,
    /// also a new one that reads the snapshot.
    @Test func muchAtOnceIsSplit() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], pad = try vault.device("iPad")
        for device in devices + [pad] { await device.engine.limitHistories(edited: 1000) }
        for number in 0..<9 {
            try await mac.engine.edit(entityID("doc:\(number)")) { document in
                let text = try document.putObject(obj: .ROOT, key: "t", ty: .Text)
                try document.spliceText(obj: text, start: 0, delete: 0, value: String(repeating: "a", count: 700))
            }
        }
        let before = vault.store.names("log").count
        try await mac.sync()
        #expect(vault.store.names("log").count == before + 5)
        #expect(try await phone.sync().rejected.isEmpty)
        try await vault.pair(pad, via: mac)
        try await vault.settle(devices + [pad])
        try await expectSame(devices + [pad])
        #expect(try await pad.contents()["doc:8"]?.contains(String(repeating: "a", count: 700)) == true)
    }

    /// No stolen device: three devices each add a lot offline. Together it's
    /// too much, and one can't take it all. The rest of the logs still counts.
    @Test func whatIsTooMuchTogetherStopsNobody() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "iPhone"), id = entityID("doc:a")
        for device in devices { await device.engine.limitHistories(edited: 1000) }
        for device in devices {
            let name = device.name
            try await device.engine.edit(id) { document in
                let text = try document.putObject(obj: .ROOT, key: name, ty: .Text)
                try document.spliceText(obj: text, start: 0, delete: 0, value: String(repeating: "a", count: 950))
            }
        }
        var tooLarge: Set<EntityID> = []
        for _ in 0..<3 { for device in devices { tooLarge.formUnion(try await device.sync().tooLarge) }; vault.clock.advance(days: 2) }
        #expect(tooLarge == [id])
        // Nor do edits that build on what another left out.
        for device in devices {
            await device.engine.limitHistories(edited: 3000, merged: 2000)
            try await device.set("doc:a", "x", device.name)
            try await device.set("person:ada", device.name, "later")
        }
        for _ in 0..<2 { for device in devices { let report = try await device.sync(); #expect(report.rejected.isEmpty && report.behind.isEmpty) } }
        for device in devices { for other in devices { #expect(try await device.value("person:ada", other.name) == "later") } }

        // The person deletes it on each.
        for device in devices { try await device.engine.delete(id) }
        for _ in 0..<3 { for device in devices { let report = try await device.sync(); #expect(report.rejected.isEmpty && report.behind.isEmpty) }; vault.clock.advance(days: 2) }
        for device in devices {
            #expect(try await device.sync().tooLarge.isEmpty)
            #expect(try await device.contents()["doc:a"] == nil, "\(device.name)")
        }
        // Then a new device gets the rest.
        let mini = try vault.device("Mini")
        await mini.engine.limitHistories(edited: 1000)
        try await vault.pair(mini, via: devices[0])
        try await vault.settle(devices + [mini])
        try await expectSame(devices + [mini])
    }

    /// A stolen device fills a document to the limit, with many heads. It can
    /// still be deleted, and that stops nobody.
    @Test(arguments: ["doc:a", "doc:\(UUID().uuidString.lowercased())"]) func aFullDocumentCanBeDeleted(name: String) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "iPhone"), mac = devices[0], pad = devices[1], phone = devices[2]
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        let document = Document()
        try document.put(obj: .ROOT, key: "blob.x", value: .String("x"))
        document.commitWith(message: nil, timestamp: vault.clock.now)
        for number in 0..<600 {
            let other = Document()
            other.actor = SyncEngine.newActor(thief.id)
            try other.put(obj: .ROOT, key: "\(number)", value: .Int(1))
            other.commitWith(message: nil, timestamp: vault.clock.now)
            try document.applyEncodedChanges(encoded: other.encodeNewChanges())
        }
        #expect(document.heads().count > 500)
        // Exactly as much as it holds.
        var room = HistoryLimit.merged
        try room.take(document.save())
        let most = HistoryLimit.merged.entries - room.entries
        for device in [mac, pad] { await device.engine.limitHistories(edited: most / 2, merged: most) }
        try await thief.write("log/\(thief.id)/\(last + 1)/\(Self.uuid())", LogBody(after: after, operations: [.init(entity: name, changes: document.encodeChangesSince(heads: []))]))
        for device in [mac, pad] {
            #expect(try await device.sync().rejected.isEmpty)
            #expect(try await device.contents()[name] != nil)
        }
        try await mac.engine.delete(entityID(name))
        try await mac.set("person:ada", "name", "Countess")
        try await mac.engine.remove(thief.id)
        for _ in 0..<3 { for device in [mac, pad] { #expect(try await device.sync().rejected.isEmpty) }; vault.clock.advance(days: 2) }
        for device in [mac, pad] {
            #expect(try await device.contents()[name] == nil, "\(device.name)")
            #expect(try await device.value("person:ada", "name") == "Countess")
        }
    }
}
