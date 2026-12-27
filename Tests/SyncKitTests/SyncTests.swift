import Automerge
import Foundation
import Testing
@testable import SyncKit

@Suite struct EntityTests {
    @Test func namesAreChecked() {
        #expect(EntityID("month:2026-12")?.kind == "month")
        #expect(EntityID("file:history/2026/2026-12.json")?.name == "history/2026/2026-12.json")
        for bad in ["", "person", ":x", "person:", "Person:x", "person:X", "person:a b", "per_son:x", "person:é"] { #expect(EntityID(bad) == nil) }
        #expect(EntityID.random(kind: "photo")?.isRandom == true)
        #expect(EntityID("month:2026-12")?.isRandom == false)
    }

    @Test func entitiesWorkWithoutAVault() async throws {
        let vault = TestVault()
        let mac = try vault.device("Mac")
        try await mac.set("person:ada", "name", "Ada")
        await #expect(throws: Stopped.self) {
            try await mac.engine.edit(entityID("person:ada")) { document in
                try document.put(obj: .ROOT, key: "name", value: .String("Half done"))
                throw Stopped()
            }
        }
        try await mac.restart()
        #expect(try await mac.value("person:ada", "name") == "Ada")
        let photo = try #require(EntityID.random(kind: "photo"))
        try await mac.set(photo.description, "place", "Rome")
        try await mac.engine.delete(photo)
        #expect(try await mac.engine.entities(kind: "photo").isEmpty)
        await #expect(throws: SyncError.deleted(photo)) { try await mac.set(photo.description, "place", "Paris") }
        #expect(vault.store.all.isEmpty)
        #expect(await mac.engine.phase == .off)
    }

    /// More than one reader takes at a time, with deleted and unknown ones.
    @Test func readsManyAtTheSameTime() async throws {
        let mac = try TestVault().device("Mac"), all = (1000..<1500).map { entityID("photo:n\($0)") }
        try await mac.engine.edit(all.map { id in (id, { try $0.put(obj: .ROOT, key: "name", value: .String(id.name)) }) }, deleting: [all[70]])
        let ids = all + [entityID("photo:none")]
        @Sendable func name(_ id: EntityID, _ document: Document) throws -> String? {
            guard case .Scalar(.String(let name))? = try document.get(obj: .ROOT, key: "name") else { return nil }
            return id.name == name ? name : nil
        }
        for _ in 0..<2 {
            let names = try await mac.engine.readAll(ids, name)
            #expect(names.count == ids.count)
            for (index, id) in ids.enumerated() { #expect(names[index] == (index == 70 || index == 500 ? nil : .some(id.name))) }
            // What was committed counts at once, also while they're read.
            async let edits: Void = { for id in all.prefix(50) { try await mac.engine.edit(id) { try $0.put(obj: .ROOT, key: "seen", value: .Boolean(true)) } } }()
            let seen = try await mac.engine.readAll(ids, name)
            try await edits
            #expect(seen == names)
            #expect(try await mac.engine.readAll(Array(all.prefix(50))) { try $1.get(obj: .ROOT, key: "seen") == .Scalar(.Boolean(true)) } == Array(repeating: true, count: 50))
            try await mac.restart()
        }
        #expect(try await mac.engine.readAll([], name).isEmpty)
        await #expect(throws: Stopped.self) { try await mac.engine.readAll(ids) { _, _ in throw Stopped() } }
    }

    @Test func saysWhatChangedSinceABookmark() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let photos = (0..<4).compactMap { _ in EntityID.random(kind: "photo") }, ada = entityID("person:ada")
        try await mac.engine.edit(photos.map { ($0, { try $0.put(obj: .ROOT, key: "name", value: .String("a")) }) })
        let first = try await mac.engine.bookmark()
        #expect(try await mac.engine.touched(since: first) == [])
        try await mac.set(photos[0].description, "name", "b")
        try await mac.engine.delete(photos[1])
        #expect(try await mac.engine.touched(since: first) == [photos[0], photos[1]])
        try await mac.restart()
        #expect(try await mac.engine.touched(since: first) == [photos[0], photos[1]])

        // That it was sent changes nothing about it. What others send does, and
        // so does erasing one once every device knows that it was deleted.
        let second = try await mac.engine.bookmark()
        try await mac.sync()
        #expect(try await mac.engine.touched(since: second) == [])
        try await phone.sync()
        try await phone.set(photos[2].description, "name", "c")
        try await phone.set(ada.description, "name", "Ada L")
        try await vault.settle(devices)
        #expect(try await mac.engine.touched(since: second) == [photos[1], photos[2], ada])
        #expect(try await mac.engine.touched(since: first) == [photos[0], photos[1], photos[2], ada])

        try await mac.engine.forgetTouched(before: second)
        #expect(try await mac.engine.touched(since: first) == nil)
        #expect(try await mac.engine.touched(since: second) == [photos[1], photos[2], ada])
        // Another device's, and one that is newer than the database.
        #expect(try await phone.engine.touched(since: second) == nil)
        #expect(try await phone.engine.bookmark() != second)
        #expect(try await phone.engine.touched(since: second) == nil)
        #expect(try await mac.engine.touched(since: Bookmark(copy: second.copy, number: 1_000_000)) == nil)
        // A clean end: nothing is left once everything is written down.
        let third = try await mac.engine.bookmark()
        try await mac.engine.forgetTouched(before: third)
        try await mac.restart()
        #expect(try await mac.engine.touched(since: third) == [])
        #expect(try await mac.engine.bookmark() == third)
    }

    @Test func theTestAppsGenesisHasItsFixedHash() throws {
        #expect(try testApp.genesis(entityID("note:x"))?.hash() == Fixed.genesis)
    }
}

@Suite struct SyncTests {
    @Test func aNewDeviceGetsEverythingAndEditsMerge() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        #expect(try await phone.value("person:ada", "name") == "Ada")
        #expect(await phone.engine.devices().map(\.name).sorted() == ["Mac", "iPhone"])

        try await mac.set("person:ada", "name", "Ada Lovelace")
        try await phone.set("person:ada", "phone", "+44")
        try await mac.write("note:hello", text: "Hello big world")
        try await phone.write("note:hello", text: "Hello world!")
        // The same new entity on both, before either knows of the other's.
        try await mac.write("note:both", text: "mac ")
        try await phone.write("note:both", text: "phone ")
        try await mac.sync()
        let report = try await phone.sync()
        #expect(report.changed == [entityID("person:ada"), entityID("note:hello"), entityID("note:both")])
        try await mac.sync()
        try await expectSame(devices)
        #expect(try await mac.value("person:ada", "name") == "Ada Lovelace")
        #expect(try await mac.value("person:ada", "phone") == "+44")
        #expect(try await mac.text("note:hello") == "Hello big world!")
        let both = try #require(try await mac.text("note:both"))
        #expect(both.contains("mac") && both.contains("phone"))
        // With nothing new, nothing goes up.
        try await vault.settle(devices)
        #expect(try await mac.sync().uploaded == 0)
    }

    /// Random offline sessions on three devices, with edits, deletions, blobs
    /// and syncs in any order, end the same everywhere.
    @Test(arguments: 0..<12) func threeDevicesConverge(seed: Int) async throws {
        var random = Seeded(seed + 1)
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "iPad")
        var photos = (0..<4).map { _ in EntityID.random(kind: "photo")!.description }
        for step in 0..<60 {
            let device = devices[Int.random(in: 0..<3, using: &random)]
            let photo = photos.randomElement(using: &random)!
            switch Int.random(in: 0..<10, using: &random) {
            case 0..<3: try await device.set("person:\(Int.random(in: 0..<3, using: &random))", "field\(step % 3)", "\(step)")
            case 3, 4: try await device.write("note:n", text: (try await device.text("note:n") ?? "") + " \(step)")
            case 5: try? await device.set(photo, "caption", "\(step)")
            case 6: _ = try? await device.engine.attach(device.file(100 + step, seed: UInt8(step)), to: entityID(photo), as: "original")
            case 7:
                try await device.engine.delete(entityID(photo))
                photos.append(EntityID.random(kind: "photo")!.description)
            case 8: try await device.engine.delete(entityID("person:\(Int.random(in: 0..<3, using: &random))"))
            default:
                try await device.sync()
                try await device.engine.uploadBlobs()
                if Bool.random(using: &random) { vault.clock.advance(days: 2) }
            }
        }
        for _ in 0..<4 {
            for device in devices {
                try await device.sync()
                try await device.engine.uploadBlobs()
            }
            vault.clock.advance(days: 2)
        }
        try await expectSame(devices)
        // What's left in the store is what the documents refer to, and it's
        // all there.
        let referred = try await devices[0].engine.main.referencedBlobs()
        #expect(vault.store.names("blob").count == referred.count)
        for reference in referred.compactMap({ BlobReference($0) }) { for device in devices { try await device.engine.download(reference) } }
        // Nothing deleted is kept, and a new device gets the same.
        for device in devices { #expect(try await device.engine.main.deadIDs().filter(\.isRandom).isEmpty) }
        let new = try vault.device("New")
        try await vault.pair(new, via: devices[1])
        try await expectSame(devices + [new])
        for device in devices + [new] { #expect(try await device.sync().rejected.isEmpty) }
    }

    @Test func nothingReadableReachesTheStore() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Alex's Mac", "Alex's iPhone")
        try await devices[0].set("person:secret-name", "secret-field", "secret-value")
        try await devices[0].engine.attach(devices[0].file(5000), to: entityID("person:secret-name"), as: "avatar")
        try await devices[0].sync()
        try await devices[0].engine.uploadBlobs()
        let needles = [Data("secret".utf8), Data("Alex".utf8), Data("person".utf8), Data("avatar".utf8), content(5000, seed: 1).prefix(32)]
        for (name, bytes) in vault.store.all {
            for needle in needles { #expect(bytes.range(of: needle) == nil, "\(name)") }
            #expect(!name.contains("secret"))
        }
        withExtendedLifetime(devices) {}
    }

    @Test func aChangedMovedOrReplacedObjectIsNotApplied() async throws {
        for change in 0..<3 {
            let vault = TestVault()
            let devices = try await vault.devices("Mac", "iPhone")
            try await devices[0].set("person:ada", "note", "Earlier")
            try await vault.settle(devices)
            let macID = await devices[0].id
            let before = try #require(vault.store.names("log").first { $0.contains(macID) })
            let known = Set(vault.store.names("log"))
            try await devices[0].set("person:ada", "name", "New")
            try await devices[0].sync()
            let name = try #require(vault.store.names("log").first { !known.contains($0) })
            let object = try #require(vault.store.all[name])
            switch change {
            case 0: vault.store.all[name]?[object.count / 2] ^= 1
            case 1: vault.store.all[name] = vault.store.all[before]
            default: vault.store.all[name] = vault.store.all[vault.store.names("seen")[0]]
            }
            let report = try await devices[1].sync()
            #expect(!report.rejected.isEmpty)
            #expect(try await devices[1].value("person:ada", "name") == "Ada")
            // Put right again, it's applied.
            vault.store.all[name] = object
            #expect(try await devices[1].sync().rejected.isEmpty)
            #expect(try await devices[1].value("person:ada", "name") == "New")
        }
    }

    /// Stops the app at every write to the store in turn, before and after
    /// it's done, while three devices edit, delete, remove a device and make
    /// snapshots. Nothing is lost.
    @Test(arguments: [false, true]) func stoppingAnywhereLosesNothing(afterwards: Bool) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for count in 0..<16 {
                group.addTask {
                    let vault = TestVault()
                    let devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0]
                    let photo = EntityID.random(kind: "photo")!
                    try await mac.engine.attach(mac.file(300), to: photo, as: "original")
                    try await mac.sync()
                    try await mac.engine.uploadBlobs()
                    try await vault.settle(devices)
                    try await devices[2].set("person:pad", "name", "From the iPad")
                    try await devices[2].sync()

                    try await mac.engine.delete(photo)
                    try await mac.set("person:ada", "name", "Stopped")
                    vault.clock.advance(days: 40)
                    let pad = await devices[2].id
                    vault.store.stop(after: count, afterwards: afterwards)
                    var wasStopped = false
                    do {
                        try await mac.engine.remove(pad)
                        try await mac.sync()
                    } catch is Stopped { wasStopped = true }
                    vault.store.stop(after: nil)
                    try await mac.restart()
                    try await mac.set("person:ada", "note", "After")
                    try await mac.sync()
                    if await mac.engine.devices().count == 3 { try await mac.engine.remove(pad) }
                    for _ in 0..<4 {
                        try await vault.settle([devices[1], mac], rounds: 1)
                        vault.clock.advance(days: 2)
                    }
                    try await expectSame([mac, devices[1]], "stopped at \(count)")
                    #expect(try await devices[1].value("person:ada", "name") == "Stopped", "stopped at \(count)")
                    #expect(try await devices[1].value("person:ada", "note") == "After", "stopped at \(count)")
                    #expect(try await devices[1].value("person:pad", "name") == "From the iPad", "stopped at \(count)")
                    #expect(vault.store.names("blob").isEmpty, "stopped at \(count)")
                    let new = try vault.device("New")
                    try await vault.pair(new, via: devices[1])
                    try await expectSame([mac, new], "stopped at \(count)")
                    return wasStopped
                }
            }
            // The first ones do stop somewhere.
            var stops = 0
            for try await wasStopped in group where wasStopped { stops += 1 }
            #expect(stops > 6)
        }
    }

    @Test func manyEditsGetFoldedIntoASnapshot() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone")
        let snapshot = vault.store.names("snap")
        for round in 0..<(SyncEngine.logsBeforeSnapshot + 3) {
            try await devices[0].set("person:ada", "round", "\(round)")
            try await devices[0].sync()
        }
        try await vault.settle(devices)
        #expect(vault.store.names("snap") != snapshot)
        #expect(vault.store.names("log").count < 10)
        let late = try vault.device("Late")
        try await vault.pair(late, via: devices[1])
        #expect(try await late.value("person:ada", "round") == "\(SyncEngine.logsBeforeSnapshot + 2)")
    }

    /// A big vault's snapshot goes up in parts, and a new device reads all.
    @Test func aBigSnapshotHasParts() async throws {
        let vault = TestVault()
        let mac = try vault.device("Mac")
        var random = SystemRandomNumberGenerator()
        for index in 0..<10 {
            let noise = Data((0..<1_000_000).map { _ in UInt8.random(in: 0...255, using: &random) })
            try await mac.engine.edit(entityID("big:\(index)")) { try $0.put(obj: .ROOT, key: "noise", value: .Bytes(noise)) }
        }
        try await mac.engine.start(savedCode: vault.code)
        #expect(vault.store.names("snap").count > 3)
        let phone = try vault.device("iPhone")
        try await vault.pair(phone, via: mac)
        #expect(try await phone.engine.entities() == mac.engine.entities())
        #expect(try await phone.engine.sync().rejected.isEmpty)
    }

    /// The store shows nothing of the keyring version a log was written
    /// under: the device waits, sends nothing, and goes on once it's there.
    @Test func aDeviceWaitsForAKeyringVersionTheStoreHoldsBack() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "iPad")
        let known = Set(vault.store.names("keys"))
        try await devices[0].engine.remove(await devices[2].id)
        try await devices[0].set("person:ada", "name", "After removal")
        try await devices[0].sync()
        vault.store.hide { $0.hasPrefix("keys/") && !known.contains($0) }
        try await devices[1].set("person:ada", "secret", "Not for the iPad")
        let logs = vault.store.names("log").count
        #expect(try await devices[1].sync().isWaitingForKeyring)
        #expect(vault.store.names("log").count == logs)
        vault.store.hide()
        try await vault.settle([devices[1], devices[0]])
        try await expectSame([devices[0], devices[1]])
    }

    @Test func aFolderHoldsTheSameObjects() async throws {
        let store = FolderObjectStore(folder: try temporaryFolder())
        try await store.create("log/a/1/x", Data([1]))
        try await store.create("snap/a/b/index", Data([2]))
        try await store.create("log/ab/1/y", Data([3]))
        try Data().write(to: store.folder.appendingPathComponent("log/a/1/x 2.icloud"))
        #expect(try await store.list("log/").sorted() == ["log/a/1/x", "log/ab/1/y"])
        #expect(try await store.list("log/a").sorted() == ["log/a/1/x", "log/ab/1/y"])
        #expect(try await store.list("log/a/") == ["log/a/1/x"])
        #expect(try await store.list("").count == 3)
        #expect(try await store.list("none/").isEmpty)
        await #expect(throws: ObjectStoreError.alreadyExists("log/a/1/x")) { try await store.create("log/a/1/x", Data()) }
        #expect(try await store.get("log/a/1/x") == Data([1]))
        try await store.delete("log/a/1/x")
        try await store.delete("log/a/1/x")
        await #expect(throws: ObjectStoreError.notFound("log/a/1/x")) { try await store.get("log/a/1/x") }
    }
}

@Suite struct DeletingTests {
    private let photo = EntityID.random(kind: "photo")!

    @Test func aDeletedEntityIsErasedOnceEveryDeviceKnowsAndNotBefore() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "iPad")
        try await devices[0].set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        try await devices[1].engine.delete(photo)
        // The iPad doesn't sync for a while.
        for _ in 0..<4 {
            try await vault.settle([devices[0], devices[1]], rounds: 1)
            vault.clock.advance(days: 2)
        }
        for device in devices.prefix(2) {
            #expect(try await device.engine.entities(kind: "photo").isEmpty)
            #expect(try await device.engine.main.entity(photo) != nil)
        }
        let old = Set(vault.store.names("snap") + vault.store.names("log"))
        for _ in 0..<4 {
            try await vault.settle(devices, rounds: 1)
            vault.clock.advance(days: 2)
        }
        for device in devices { #expect(try await device.engine.main.entity(photo) == nil) }
        // Nothing that held it is left in the store.
        #expect(old.isDisjoint(with: vault.store.all.keys))
        let new = try vault.device("New")
        try await vault.pair(new, via: devices[2])
        #expect(try await new.engine.main.entity(photo) == nil)
        try await expectSame(devices + [new])
    }

    /// An old snapshot can show up late, or hold what a removed device wrote.
    @Test func anErasedEntityStaysErasedWhateverIsReadLater() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone")
        let mac = devices[0].engine
        try await devices[0].set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        let old = try #require(try await mac.main.entity(photo))
        try await mac.delete(photo)
        for _ in 0..<4 {
            try await vault.settle(devices, rounds: 1)
            vault.clock.advance(days: 2)
        }
        let new = try vault.device("New")
        try await vault.pair(new, via: devices[1])
        for device in devices + [new] {
            #expect(try await device.engine.main.entity(photo) == nil)
            try await device.engine.receiveAgain(old)
            #expect(try await device.engine.main.entity(photo) == nil)
            await #expect(throws: SyncError.deleted(photo)) { try await device.set(photo.description, "place", "Oslo") }
        }
        try await expectSame(devices + [new])
    }

    @Test func anEditThatDidntKnowBringsItBack() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone")
        try await devices[0].set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        #expect(try await devices[0].engine.revival(of: photo) == nil)
        try await devices[0].engine.delete(photo)
        #expect(try await devices[0].engine.revival(of: photo) == nil)
        try await devices[1].set(photo.description, "caption", "Holiday")
        try await devices[1].sync()
        #expect(try await devices[0].sync().revived == [photo])
        try await vault.settle(devices)
        try await expectSame(devices)
        for device in devices {
            let revival = try #require(try await device.engine.revival(of: photo))
            #expect(await device.engine.writer(revival.deletedOn)?.name == "Mac")
            #expect(await device.engine.writer(revival.editedOn)?.name == "iPhone")
        }
        #expect(try await devices[0].value(photo.description, "place") == "Rome")
        #expect(try await devices[1].value(photo.description, "caption") == "Holiday")
        // It stays listed where it was gone until the person decides there.
        try await devices[0].restart()
        #expect(try await devices[0].engine.returned() == [photo])
        #expect(try await devices[1].engine.returned().isEmpty)
        try await devices[0].engine.keep(photo)
        try await devices[0].restart()
        #expect(try await devices[0].engine.returned().isEmpty)
        // Deleted again, now that both edits are known, it stays gone.
        try await devices[1].engine.delete(photo)
        try await vault.settle(devices)
        #expect(try await devices[0].engine.revival(of: photo) == nil)
    }

    /// Two devices had it gone, and both ask. The answer on one counts on
    /// both, also after a snapshot from before it, until it's deleted again.
    @Test(arguments: [false, true]) func keepingItCountsOnEveryDevice(isNews: Bool) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        func comeBack(_ caption: String) async throws {
            // The iPad edits what it doesn't know is gone.
            try await mac.engine.delete(photo)
            try await mac.sync()
            try await phone.sync()
            try await pad.set(photo.description, "caption", caption)
            try await pad.sync()
        }
        try await mac.set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        try await comeBack("Holiday")
        #expect(try await mac.sync().revived == [photo])
        if !isNews {
            #expect(try await phone.sync().revived == [photo])
            #expect(try await phone.engine.returned() == [photo])
        }
        let known = try await mac.engine.main.entity(photo), old = try #require(known)
        try await mac.engine.keep(photo)
        #expect(try await mac.engine.hasUnsentEdits())
        try await mac.sync()
        #expect(try await phone.sync().revived.isEmpty)
        #expect(try await phone.engine.returned().isEmpty)
        #expect(try await phone.engine.unhandledChanges().revived.isEmpty)
        for device in [mac, phone] { try await device.engine.receiveAgain(old) }
        try await vault.settle(devices)
        try await expectSame(devices)
        let new = try vault.device("New")
        try await vault.pair(new, via: pad)
        for device in devices + [new] {
            #expect(try await device.engine.returned().isEmpty)
            #expect(try await device.engine.revival(of: photo) == nil)
            #expect(try await device.value(photo.description, "caption") == "Holiday")
        }
        try await comeBack("Again")
        for device in [mac, phone] {
            try await device.sync()
            #expect(try await device.engine.returned() == [photo])
            #expect(try await device.engine.revival(of: photo)?.deletedOn == mac.id)
        }
        try await vault.settle(devices + [new])
        try await expectSame(devices + [new])
    }

    /// What was kept while others see the same deletion again isn't taken for
    /// sent.
    @Test func keptGoesOutThoughTheDeletionIsKnown() throws {
        var entity = StoredEntity(id: photo, document: Document())
        try entity.document.put(obj: .ROOT, key: "a", value: .Int(1))
        let mark = Tombstone(heads: Data(repeating: 1, count: 32), at: Date(timeIntervalSince1970: 1), device: UUID().uuidString.lowercased())
        entity.add([mark], sent: true)
        #expect(entity.isUnanswered)
        entity.keep()
        entity.add([mark], sent: true)
        #expect(entity.marks.count == 1 && entity.marks[0].tombstone.isKept == true && !entity.marks[0].isSent)
        entity.add([entity.marks[0].tombstone], sent: true)
        #expect(entity.marks[0].isSent && !entity.isUnanswered)
    }

    /// Deleted on two devices at once, each with an edit the other hadn't
    /// seen: both people wanted it gone.
    @Test func deletedTwiceStaysDeleted() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone")
        try await devices[0].set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        for device in devices {
            try await device.set(photo.description, "caption", device.name)
            try await device.engine.delete(photo)
        }
        try await vault.settle(devices)
        for device in devices { #expect(try await device.engine.entities(kind: "photo").isEmpty) }
    }

    @Test func anEntityWithANaturalKeyCanBeMadeAgain() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), month = entityID("month:2026-12")
        try await devices[0].set(month.description, "total", "1")
        try await vault.settle(devices)
        try await devices[0].engine.delete(month)
        for _ in 0..<3 {
            try await vault.settle(devices)
            vault.clock.advance(days: 2)
        }
        #expect(try await devices[1].engine.entities(kind: "month").isEmpty)
        try await devices[1].set(month.description, "total", "2")
        try await vault.settle(devices)
        #expect(try await devices[0].value(month.description, "total") == "2")
    }
}

private extension SyncEngine {
    /// Reads an entity as from an old snapshot.
    func receiveAgain(_ old: StoredEntity) throws {
        try main.change { _ in try receive(old.id.description, document: old.document.save(), tombstones: [], into: main) }
        #expect(try unhandledChanges().changed.isEmpty)
    }
}
