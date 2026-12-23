import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// What a stolen device that runs modified software can put into the data, and
/// what's left of it once the device is removed.
@Suite struct HostileDataTests {
    static func uuid() -> String { UUID().uuidString.lowercased() }
    static let clashSeeds: Range<Int> = {
        let environment = ProcessInfo.processInfo.environment, first = environment["SYNCKIT_SEED"].flatMap(Int.init) ?? 0
        return first..<first + max(12, environment["SYNCKIT_CHAOS"].flatMap(Int.init) ?? 0)
    }()

    /// A stolen device refers to blobs that never existed, and then no more.
    @Test func aMadeUpBlobIsntDeletedChunkByChunk() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let reference = "\(await phone.id)/\(Self.uuid())/\(1 << 40)/\(Data(count: 32).hex)"
        try await phone.set("album:a", "blob.x", reference)
        try await vault.settle(devices)
        try await phone.set("album:a", "blob.x", nil)
        try await phone.sync()
        let before = vault.store.writes
        try await mac.engine.remove(await phone.id)
        for _ in 0..<4 { try await mac.sync(); vault.clock.advance(days: 1) }
        #expect(vault.store.writes - before < 100, "\(vault.store.writes - before) writes")
    }

    /// Two changes of a stolen device with the same actor and number, one for
    /// each of the others.
    @Test func twoChangesWithOneNameDontSplitTheVault() async throws {
        let vault = TestVault(), mac = try await vault.first(), store = ViewStore(vault.store), pad = try TestDevice("iPad", store, vault.clock), phone = try vault.device("iPhone")
        try await vault.pair(pad, via: mac)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, pad, phone])
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let actor = SyncEngine.newActor(thief.id)
        func document(_ field: String) throws -> Document {
            let document = Document()
            document.actor = actor
            try document.put(obj: .ROOT, key: field, value: .String("x"))
            document.commitWith(message: nil, timestamp: vault.clock.now)
            return document
        }
        let one = try document("one"), two = try document("two"), random = Self.uuid()
        let log = "log/\(thief.id)/\(last + 1)/\(random)"
        store.hide { $0.hasSuffix(random) }
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        try await thief.write(log, LogBody(after: after, previous: await phone.engine.state.tag(of: thief.id, last),
                                           operations: [Operation(entity: "doc:a", changes: one.encodeNewChanges(), heads: one.heads().raw())]))
        #expect(try await mac.sync().rejected.isEmpty)
        #expect(try await mac.value("doc:a", "one") == "x")
        try await thief.store.delete(log)
        var covers = after
        covers[thief.id] = last + 1
        let snapshot = "snap/\(thief.id)/\(Self.uuid())"
        try await thief.write(snapshot + "/1", SnapshotPart(entities: [.init(entity: "doc:a", document: two.save())]))
        try await thief.write(snapshot + "/index", SnapshotIndex(covers: covers, tags: [thief.id: try #require(LogTag.of(random))], at: Date(), parts: 1, dropped: [], erased: Data()))
        store.hide()
        try await pad.sync()
        #expect(try await pad.value("doc:a", "two") == "x")
        try await mac.engine.remove(thief.id)
        try await vault.settle([mac, pad])
        for (index, device) in [mac, pad].enumerated() {
            try await device.set("doc:a", "from\(index)", "y")
            try await device.sync()
            try await device.set("person:ada", "from\(index)", "y")
        }
        for _ in 0..<12 { try await vault.settle([mac, pad], rounds: 1); vault.clock.advance(days: 1.5) }
        for device in [mac, pad] {
            try await device.sync()
            for index in 0..<2 { #expect(try await device.value("person:ada", "from\(index)") == "y", "\(device.name)") }
        }
        // Nor does the code help.
        await #expect(throws: Never.self) { try await pad.engine.recover(with: vault.code, keeping: [await mac.id], keepingEdits: true, acceptingLosses: true) }
    }

    /// A stolen device refers to someone's photo with another size and hash,
    /// and then no more. The photo's own entity still refers to it.
    @Test(arguments: [false, true]) func aFalseReferenceDeletesNoPhoto(isRemovedAtOnce: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let photo = entityID("photo:a"), data = content(1000, seed: 1), reference = try await mac.engine.attach(data, to: photo, as: "original")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await vault.settle(devices)
        _ = try await pad.blob(reference)
        let parts = reference.description.split(separator: "/")
        try await phone.set("album:a", "blob.x", "\(parts[0])/\(parts[1])/5/\(Data(count: 32).hex)")
        try await phone.sync()
        if !isRemovedAtOnce { try await vault.settle(devices) }
        try await phone.set("album:a", "blob.x", nil)
        try await phone.sync()
        if isRemovedAtOnce { try await mac.engine.remove(await phone.id) }
        for _ in 0..<4 {
            for device in isRemovedAtOnce ? [mac, pad] : devices { try await device.sync() }
            vault.clock.advance(days: 1)
        }
        for device in [mac, pad] {
            #expect(try await device.engine.blobs(of: photo)["original"] == reference)
            #expect(device.engine.isOnDevice(reference), "\(device.name)")
        }
        #expect(!vault.store.names("blob").isEmpty)
    }

    /// The same made-up blob keeps the thief from being removed: the sync
    /// before the removal deletes its chunks one by one.
    @Test func aMadeUpBlobDoesntDelayTheRemoval() async throws {
        let vault = TestVault(), store = HookStore(vault.store), phone = try vault.device("iPhone"), mac = try TestDevice("Mac", store, vault.clock)
        try await mac.engine.start(savedCode: vault.code)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        let reference = "\(await phone.id)/\(Self.uuid())/\(1 << 40)/\(Data(count: 32).hex)"
        try await phone.set("album:a", "blob.x", reference)
        try await vault.settle([mac, phone])
        try await phone.set("album:a", "blob.x", nil)
        try await phone.sync()
        let keys = vault.store.names("keys").count, deleted = Box<Int>()
        deleted.value = 0
        store.on(delete: { _ in if vault.store.names("keys").count == keys { deleted.value = (deleted.value ?? 0) + 1 } })
        try await mac.engine.remove(await phone.id)
        #expect((deleted.value ?? 0) < 100, "\(deleted.value ?? 0) requests before the thief was out")
    }

    /// A stolen device sends a change that builds on one nobody has, without
    /// saying which heads it leads to, and then another with the same actor
    /// and number.
    @Test func aChangeThatWaitsForNothingBreaksNoEntity() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        let base = Document(), actor = SyncEngine.newActor(thief.id)
        base.actor = SyncEngine.newActor(thief.id)
        try base.put(obj: .ROOT, key: "base", value: .String("x"))
        base.commitWith(message: nil, timestamp: vault.clock.now)
        let known = base.heads(), orphan = base.fork()
        orphan.actor = actor
        try orphan.put(obj: .ROOT, key: "orphan", value: .String("x"))
        orphan.commitWith(message: nil, timestamp: vault.clock.now)
        let other = Document()
        other.actor = actor
        try other.put(obj: .ROOT, key: "other", value: .String("x"))
        other.commitWith(message: nil, timestamp: vault.clock.now)
        let changes = [try orphan.encodeChangesSince(heads: known), other.encodeNewChanges()]
        for (index, changes) in changes.enumerated() {
            try await thief.write("log/\(thief.id)/\(last + 1 + index)/\(Self.uuid())", LogBody(after: after, operations: [Operation(entity: "person:ada", changes: changes)]))
        }
        for device in [mac, pad] { await #expect(throws: Never.self, "\(device.name)") { try await device.sync() } }
        await #expect(throws: Never.self) { try await mac.value("person:ada", "name") }
        await #expect(throws: Never.self) { try await mac.engine.remove(thief.id) }
        for _ in 0..<4 {
            for device in [mac, pad] { await #expect(throws: Never.self) { try await device.sync() } }
            vault.clock.advance(days: 1.5)
        }
        await #expect(throws: Never.self) { try await mac.set("person:ada", "name", "New") }
        await #expect(throws: Never.self) { try await mac.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true) }
    }

    /// A stolen device sends a small change whose operation has the highest
    /// number. Automerge applies and saves it, but doesn't load the result.
    @Test(arguments: [0xffff_ffff, 0xffff_fffe] as [UInt64]) func aHugeOperationNumberBreaksNoEntity(number: UInt64) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        let document = Document()
        document.actor = SyncEngine.newActor(thief.id)
        try document.put(obj: .ROOT, key: "thief", value: .String("x"))
        document.commitWith(message: nil, timestamp: vault.clock.now)
        let change = forged(document.encodeNewChanges(), startOp: number), copy = Document()
        try copy.applyEncodedChanges(encoded: change)
        try await thief.write("log/\(thief.id)/\(last + 1)/\(Self.uuid())",
                              LogBody(after: after, operations: [Operation(entity: "person:ada", changes: change, heads: copy.heads().raw())]))
        for device in [mac, pad] { _ = try? await device.sync() }
        await #expect(throws: Never.self, "removing it") { try await mac.engine.remove(thief.id) }
        // The person goes on.
        for step in 0..<3 {
            await #expect(throws: Never.self, "editing") { try await mac.set("person:ada", "name", "New \(step)") }
            #expect((try? await mac.value("person:ada", "name")) == "New \(step)", "reading")
            await #expect(throws: Never.self, "the Mac's sync") { try await mac.sync() }
            await #expect(throws: Never.self, "the iPad's sync") { try await pad.sync() }
            vault.clock.advance(days: 31)
        }
        await #expect(throws: Never.self, "recovering") { try await mac.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true) }
    }

    /// Every device gets another change of a stolen device under the same
    /// name, for one entity or two. All of them agree again, with what each of
    /// them added.
    @Test(arguments: clashSeeds) func clashingChangesEndWell(seed: Int) async throws {
        var random = Seeded(seed + 1)
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "Air", "iPhone"), honest = Array(devices[0..<3])
        let entities = ["doc:a", "doc:b"], actors = entities.map { _ in SyncEngine.newActor(Self.uuid()) }
        let old = Bool.random(using: &random)
        if old { for entity in entities { try await devices[0].set(entity, "old", "x") } }
        try await vault.settle(devices)
        let thief = try await Thief(devices[3], vault), last = await devices[3].engine.state.applied[thief.id] ?? 0
        var covers = await devices[3].engine.state.applied
        covers[thief.id] = last + 1
        var added: [(entity: String, field: String)] = []
        func edit(_ device: TestDevice) async throws {
            let entity = entities.randomElement(using: &random) ?? "", field = "f\(added.count)"
            try await device.set(entity, field, "x")
            added.append((entity, field))
        }
        for device in honest {
            if Bool.random(using: &random) { try await edit(device) }
            var parts: [SnapshotEntity] = []
            for (entity, actor) in zip(entities, actors) where Int.random(in: 0..<4, using: &random) > 0 {
                let document = try await devices[3].engine.read(entityID(entity)) { $0.fork() } ?? Document()
                document.actor = actor
                for _ in 0..<Int.random(in: 1...2, using: &random) {
                    try document.put(obj: .ROOT, key: "thief", value: .String(Self.uuid()))
                    document.commitWith(message: nil, timestamp: vault.clock.now)
                }
                parts.append(SnapshotEntity(entity: entity, document: document.save()))
            }
            let snapshot = "snap/\(thief.id)/\(Self.uuid())"
            try await thief.write(snapshot + "/1", SnapshotPart(entities: parts))
            try await thief.write(snapshot + "/index", SnapshotIndex(covers: covers, tags: [:], at: Date(), parts: 1, dropped: [], erased: Data()))
            // Another's edit may build on what this one doesn't have.
            _ = try await device.sync()
            for name in try await thief.store.list("snap/\(thief.id)/") { try await thief.store.delete(name) }
            if Bool.random(using: &random) { try await edit(device) }
        }
        try await honest.randomElement(using: &random)?.engine.remove(thief.id)
        for _ in 0..<Int.random(in: 0..<30, using: &random) {
            guard let device = honest.randomElement(using: &random) else { continue }
            if Bool.random(using: &random) { try await edit(device) } else { try await device.sync() }
            if Int.random(in: 0..<4, using: &random) == 0 { vault.clock.advance(days: 0.7) }
        }
        // Nobody notices what only the stolen device touched.
        for device in honest {
            for entity in entities { try await device.set(entity, device.name, "x") }
            try await device.sync()
        }
        for _ in 0..<10 { try await vault.settle(honest, rounds: 1); vault.clock.advance(days: 1.1) }
        try await vault.settle(honest)
        for device in honest {
            #expect(try await device.sync().rejected.isEmpty, "\(device.name)")
            for (entity, field) in added { #expect(try await device.value(entity, field) == "x", "\(device.name) \(entity) \(field)") }
            #expect(await device.engine.state.stuck.isEmpty)
        }
        try await expectSame(honest)
    }

    /// What a stolen device's snapshot says about devices that never existed
    /// stays in everything the others write.
    @Test func madeUpDevicesInASnapshotStopNobody() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        for device in devices { try await device.set("person:ada", "early" + device.name, "x") }
        try await vault.settle(devices)
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        var covers: [String: Int] = [thief.id: last + 1]
        while covers.count < (1 << 16) - 1 { covers[Self.uuid()] = 1 }
        let name = "snap/\(thief.id)/\(Self.uuid())/index"
        try await thief.write(name, SnapshotIndex(covers: covers, tags: [:], at: Date(), parts: 0, dropped: [], erased: Data()))
        for device in [mac, pad] { _ = try await device.sync() }
        try await mac.engine.remove(thief.id)
        for device in [mac, pad] {
            _ = try await device.sync()
            try await device.set("person:ada", device.name, "x")
        }
        for _ in 0..<2 { try await vault.settle([mac, pad], rounds: 1); vault.clock.advance(days: 1.5) }
        #expect(await mac.engine.state.applied.count < 10)
        for device in [mac, pad] {
            #expect(try await device.sync().rejected.isEmpty)
            for field in ["Mac", "iPad"] { #expect(try await device.value("person:ada", field) == "x", "\(device.name)") }
        }
        try await expectSame([mac, pad])
    }

    /// A stolen device deletes an entity twice, each time with 130 MB of
    /// zeros for heads, which take little space in the store.
    @Test func hugeTombstonesLeaveSnapshotsReadable() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let thief = try await Thief(phone, vault), last = await phone.engine.state.applied[thief.id] ?? 0
        let after = await phone.engine.state.applied.filter { $0.key != thief.id }
        for number in 1...2 {
            let mark = Tombstone(heads: Data(repeating: UInt8(number), count: 130_000_001), at: Date(timeIntervalSince1970: Double(number)), device: thief.id)
            try await thief.write("log/\(thief.id)/\(last + number)/\(Self.uuid())", LogBody(after: after, operations: [Operation(entity: "person:ada", tombstones: [mark])]))
        }
        #expect(try await !mac.sync().rejected.isEmpty)
        try await mac.engine.remove(thief.id)
        for _ in 0..<3 {
            let report = try await mac.sync()
            #expect(report.rejected.isEmpty, "\(report.rejected)")
            vault.clock.advance(days: 1.5)
        }
        let new = try vault.device("New")
        try await vault.pair(new, via: mac)
        try await vault.settle([mac, new])
        #expect(await new.engine.phase == .on)
    }
}

// MARK: Automerge

func uleb(_ value: UInt64) -> Data { var value = value, out = Data(); repeat { var byte = UInt8(value & 127); value >>= 7; if value > 0 { byte |= 128 }; out.append(byte) } while value > 0; return out }

/// The same change with other numbers.
func forged(_ change: Data, seq: UInt64? = nil, startOp: UInt64? = nil) -> Data {
    let bytes = [UInt8](change)
    precondition(bytes[8] == 1)
    var at = 9
    func read() -> UInt64 { var result: UInt64 = 0, shift: UInt64 = 0; while true { let byte = bytes[at]; at += 1; result |= UInt64(byte & 127) << shift; shift += 7; if byte < 128 { return result } } }
    _ = read()
    let start = at
    at += Int(read()) * 32
    at += Int(read())
    let head = Data(bytes[start..<at]), oldSeq = read(), oldOp = read()
    let content = head + uleb(seq ?? oldSeq) + uleb(startOp ?? oldOp) + Data(bytes[at...])
    let hashed = Data([1]) + uleb(UInt64(content.count)) + content
    return Data(bytes[0..<4]) + Data(SHA256.hash(data: hashed)).prefix(4) + hashed
}

@Suite struct ForgedChangeTests {
    static func fixed(_ content: Data) -> Data {
        let hashed = Data([1]) + uleb(UInt64(content.count)) + content
        return Data([0x85, 0x6f, 0x4a, 0x83]) + Data(SHA256.hash(data: hashed)).prefix(4) + hashed
    }

    /// Changes with a few wrong bytes and the right hash. What the rules let
    /// through loads again, and can be edited and merged. `AM_FUZZ` sets how
    /// many, and `AM_SEED` which.
    @Test func whatPassesCanBeGoneOnWith() throws {
        let environment = ProcessInfo.processInfo.environment
        var random = Seeded(environment["AM_SEED"].flatMap(Int.init) ?? 1), outcomes: [String: Int] = [:]
        let base = Document()
        try base.put(obj: .ROOT, key: "name", value: .String("Ada"))
        let text = try base.putObject(obj: .ROOT, key: "text", ty: .Text), list = try base.putObject(obj: .ROOT, key: "list", ty: .List), map = try base.putObject(obj: .ROOT, key: "map", ty: .Map)
        try base.spliceText(obj: text, start: 0, delete: 0, value: "Hello")
        try base.insert(obj: list, index: 0, value: .Counter(3))
        base.commitWith(message: nil, timestamp: Date())
        let next = base.fork(), known = base.heads()
        try next.spliceText(obj: text, start: 1, delete: 2, value: "abc")
        try next.insert(obj: list, index: 1, value: .Int(5))
        try next.increment(obj: list, index: 0, by: 2)
        try next.put(obj: map, key: "k", value: .Bytes(Data([1, 2])))
        try next.delete(obj: .ROOT, key: "name")
        try next.mark(obj: text, start: 0, end: 3, expand: .both, name: "bold", value: .Boolean(true))
        next.commitWith(message: "m", timestamp: Date())
        let small = Document()
        try small.put(obj: .ROOT, key: "a", value: .String("x"))
        try small.delete(obj: .ROOT, key: "a")
        let raw = [base.encodeNewChanges(), try next.encodeChangesSince(heads: known), small.encodeNewChanges()]
        let bodies = raw.filter { [UInt8]($0)[8] == 1 }.map { change -> Data in
            let bytes = [UInt8](change)
            var at = 9
            while bytes[at] > 127 { at += 1 }
            return Data(bytes[(at + 1)...])
        }
        let bytes = base.save()
        for round in 0..<(environment["AM_FUZZ"].flatMap(Int.init) ?? 1000) {
            var content = [UInt8](bodies.randomElement(using: &random)!)
            for _ in 0..<Int.random(in: 1...3, using: &random) {
                let place = Int.random(in: 0..<content.count, using: &random)
                switch Int.random(in: 0..<4, using: &random) {
                case 0: content[place] = UInt8.random(in: 0...255, using: &random)
                case 1: content[place] ^= 1 << UInt8.random(in: 0..<8, using: &random)
                case 2: content[place] = [0, 1, 127, 128, 255].randomElement(using: &random)!
                default: content[place] = content[place] &+ 1
                }
            }
            let change = Self.fixed(Data(content))
            let target = round % 5 == 0 ? Document() : try Document(bytes)
            guard (try? target.applyEncodedChanges(encoded: change)) != nil else { outcomes["refused", default: 0] += 1; continue }
            guard (try? target.requireSound(since: round % 5 == 0 ? [] : base.heads())) != nil else { outcomes["unsound", default: 0] += 1; continue }
            let heads = target.heads(), saved = target.save()
            do {
                let loaded = try Document(saved)
                if loaded.heads() != heads { outcomes["other heads", default: 0] += 1 }
                _ = render(.ROOT, .Map, loaded)
                for key in loaded.keys(obj: .ROOT) { _ = try loaded.getAll(obj: .ROOT, key: key) }
                for hash in heads { _ = loaded.change(hash: hash)?.timestamp }
                do {
                    try loaded.put(obj: .ROOT, key: "b", value: .String("y"))
                    loaded.commitWith(message: nil, timestamp: Date())
                    let again = try Document(loaded.save()), other = try Document(bytes)
                    try other.applyEncodedChanges(encoded: loaded.encodeChangesSince(heads: base.heads().isSubset(of: heads) ? base.heads() : []))
                    try other.merge(other: again)
                    outcomes[render(.ROOT, .Map, other) == render(.ROOT, .Map, again) || round % 5 == 0 ? "fine" : "differs", default: 0] += 1
                } catch { outcomes["breaks later: \("\(error)".prefix(150))", default: 0] += 1}
            } catch { outcomes["doesn't load: \("\(error)".prefix(150))", default: 0] += 1}
        }
        for (outcome, count) in outcomes.sorted(by: { $0.key < $1.key }) { print("=", outcome, count) }
        // Changes that clash with the base's own are settled elsewhere.
        #expect(outcomes.keys.allSatisfy { ["fine", "refused", "unsound"].contains($0) || $0.contains("duplicate seq") })
    }
}
