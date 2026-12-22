import Foundation
import Testing
@testable import SyncKit

/// What the store may hold after a fault, or because someone put it there.
@Suite struct DamageTests {
    /// A copy of a version under a number written another way.
    @Test func aVersionUnderAnotherNumberIsIgnored() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone")
        let name = try #require(vault.store.names("keys").first { $0.contains("/2/") })
        for other in ["/02/", "/+2/", "/3/"] { vault.store.all[name.replacingOccurrences(of: "/2/", with: other)] = vault.store.all[name] }
        try await devices[1].sync()
        try await devices[1].restart()
        try await devices[1].sync()
    }

    /// Nested so deeply that a parser which calls itself would crash.
    @Test(arguments: ["xml", "text", "binary"]) func deepNestingIsOnlyDamage(kind: String) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), count = 300_000
        var parts = try #require(vault.store.names("keys").first { $0.contains("/2/") }).split(separator: "/").map(String.init)
        parts[3] = String(repeating: "a", count: 64)
        let data: Data
        switch kind {
        case "xml":
            data = Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\">" + String(repeating: "<array>", count: count)
                + String(repeating: "</array>", count: count) + "</plist>").utf8)
        case "text": data = Data(String(repeating: "(", count: count).utf8)
        default:
            func bytes(_ number: Int) -> Data { withUnsafeBytes(of: UInt32(number).bigEndian) { Data($0) } }
            var binary = Data("bplist00".utf8), offsets: [Int] = []
            for index in 0..<count {
                offsets.append(binary.count)
                binary += [0xA1] + bytes(index + 1)
            }
            offsets.append(binary.count)
            binary.append(0x09)
            let table = binary.count
            for offset in offsets { binary += bytes(offset) }
            binary += [0, 0, 0, 0, 0, 0, 4, 4]
            for number in [offsets.count, 0, table] { binary += bytes(0) + bytes(number) }
            data = binary
        }
        vault.store.all[parts.joined(separator: "/")] = data
        try await devices[1].sync()
    }

    /// A log is damaged for good. A snapshot has what was in it.
    @Test func aSnapshotGetsPastADamagedLog() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let known = Set(vault.store.names("log")), macID = await mac.id
        try await mac.set("person:ada", "name", "New")
        try await mac.sync()
        let name = try #require(vault.store.names("log").first { !known.contains($0) })
        vault.store.all[name]?[200] ^= 1
        try await mac.set("person:ada", "city", "London")
        try await mac.sync()
        let report = try await phone.sync()
        #expect(report.behind == [macID])
        #expect(report.rejected.count == 1)
        #expect(try await phone.value("person:ada", "city") == nil)
        // After a day it asks, and the Mac answers.
        vault.clock.advance(days: 1.1)
        try await vault.settle(devices)
        #expect(try await phone.value("person:ada", "city") == "London")
        #expect(try await phone.sync().behind.isEmpty)
        #expect(try await phone.value("person:ada", "name") == "New")
        let marker = try #require(await phone.engine.state.lastSeen)
        #expect(marker.missing == nil)
    }

    /// The writer is lost, but another device has read the log.
    @Test func anotherDeviceAnswersForADamagedLog() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0]
        let known = Set(vault.store.names("log"))
        try await mac.set("person:ada", "name", "New")
        try await mac.sync()
        try await devices[1].sync()
        let name = try #require(vault.store.names("log").first { !known.contains($0) })
        vault.store.all[name] = Data("nothing".utf8)
        for _ in 0..<4 {
            for device in devices[1...] { try await device.sync() }
            vault.clock.advance(days: 1.1)
        }
        #expect(try await devices[2].value("person:ada", "name") == "New")
    }

    /// The store can't hand over one object. Only its writer's news waits.
    @Test func oneObjectThatCantBeReadHoldsUpOnlyItsDevice() async throws {
        let vault = TestVault(), store = HookStore(vault.store), mac = try await vault.first(), pad = try vault.device("iPad")
        let phone = try TestDevice("iPhone", store, vault.clock)
        try await vault.pair(phone, via: mac)
        try await vault.pair(pad, via: mac)
        try await vault.settle([mac, phone, pad])
        let macID = await mac.id
        try await mac.set("person:ada", "a", "1")
        try await mac.sync()
        try await pad.set("person:bob", "b", "2")
        try await phone.set("person:carl", "c", "3")
        store.on(get: { name in if name.contains(macID), !name.hasPrefix("keys/") { throw ObjectStoreError.unavailable(name) } })
        // The iPad hasn't read the Mac's log, so its own doesn't build on it.
        try await pad.engine.sync()
        let report = try await phone.sync()
        #expect(!report.unavailable.isEmpty)
        #expect(report.behind.contains(macID))
        #expect(report.uploaded > 0)
        store.on()
        #expect(try await phone.sync().unavailable.isEmpty)
        #expect(try await phone.value("person:ada", "a") == "1")
        #expect(try await phone.value("person:bob", "b") == "2")
    }

    /// Part of a download didn't reach the disk before a power cut.
    @Test func aDamagedPartIsFetchedAgain() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let source = try mac.file(2 * BlobReference.chunkSize + 10), content = try Data(contentsOf: source)
        let reference = try await mac.engine.attach(source, to: entityID("album:a"), as: "s")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await phone.sync()
        let part = SyncEngine.blobFile(phone.folder, reference.fileName + ".part"), chunk = BlobFile.sealedChunkSize
        let whole = BlobFile(url: phone.folder.appendingPathComponent("whole"), key: await phone.engine.main.key.blob(reference.fileName))
        _ = try whole.write(contentsOf: source)
        let sealed = try Data(contentsOf: whole.url)
        for damaged in [Data(count: chunk), sealed.prefix(chunk) + Data(count: chunk), sealed.prefix(chunk + 5), sealed, sealed + Data([1]), Data()] {
            try damaged.write(to: part)
            #expect(try await phone.blob(reference) == content)
            #expect(try await phone.engine.evict(reference))
        }
    }

    @Test func aDatabaseThatCantOpenSaysWhy() throws {
        let folder = try temporaryFolder()
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("a.sqlite-lock"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("b.sqlite"), withIntermediateDirectories: true)
        try Data(String(repeating: "This is no database. ", count: 100).utf8).write(to: folder.appendingPathComponent("c.sqlite"))
        func open(_ name: String) throws -> Database { try Database(url: folder.appendingPathComponent(name)) { _ in Data(repeating: 1, count: 32) } }
        for name in ["a.sqlite", "b.sqlite"] { #expect(throws: DatabaseError.self) { try open(name) } }
        // It could as well be one with another key.
        #expect(throws: SyncError.unreadableCopy) { try open("c.sqlite") }
        let first = try open("d.sqlite")
        #expect(throws: SyncError.inUse) { try open("d.sqlite") }
        first.close()
        try open("d.sqlite").close()
    }

    /// The store loses sight of the version this device follows.
    @Test func aVersionThatShowsLateIsNoLoss() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0]
        vault.clock.advance(days: 3)
        let id = try #require(await mac.engine.keyring).id.hex
        vault.store.hide { $0.hasSuffix(id) }
        try await mac.sync()
        vault.clock.advance(days: 1.1)
        await #expect(throws: SyncError.wentBackwards("keys")) { try await mac.sync() }
        vault.store.hide()
        try await mac.sync()
        vault.store.hide { $0.hasSuffix(id) }
        try await mac.sync()
    }
}

@Suite struct FolderStoreTests {
    @Test func anEmptyFolderGoes() async throws {
        let folder = try temporaryFolder(), store = FolderObjectStore(folder: folder)
        try await store.create("log/v/a/1/x", Data([1]))
        try await store.create("log/v/a/2/y", Data([2]))
        try await store.delete("log/v/a/1/x")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("log/v/a").path) == ["2"])
        try await store.delete("log/v/a/2/y")
        try await store.delete("log/v/a/2/y")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(try await store.list("log/").isEmpty)
    }

    /// One device deletes the folders that another is about to write in.
    @Test func foldersComeAndGoAtOnce() async throws {
        let store = FolderObjectStore(folder: try temporaryFolder())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for device in 0..<4 {
                group.addTask {
                    for number in 0..<150 {
                        try await store.create("log/v/a/\(device)-\(number)", Data([1]))
                        try await store.delete("log/v/a/\(device)-\(number)")
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(try await store.list("").isEmpty)
    }

    @Test func theFolderMayBeALink() async throws {
        let folder = try temporaryFolder(), link = folder.deletingLastPathComponent().appendingPathComponent("link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        defer { try? FileManager.default.removeItem(at: link) }
        let store = FolderObjectStore(folder: link)
        try await store.create("keys/a/1/b", Data([1]))
        #expect(try await store.list("") == ["keys/a/1/b"])
        #expect(try await store.list("keys/a/") == ["keys/a/1/b"])
        #expect(try await store.get("keys/a/1/b") == Data([1]))
        await #expect(throws: ObjectStoreError.alreadyExists("keys/a/1/b")) { try await store.create("keys/a/1/b", Data([2])) }
    }
}
