import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// Edits that only an unusual chain of events could lose.
@Suite struct RareLossTests {
    private func added(_ vault: TestVault, _ body: () async throws -> Void) async throws -> Set<String> {
        let before = Set(vault.store.all.keys)
        try await body()
        return Set(vault.store.all.keys).subtracting(before)
    }

    // MARK: Holding edits

    /// The Mac edits a photo that the Studio deletes, and is removed before the
    /// Studio has read that. Only the iPad has, and it holds its edits.
    @Test(arguments: [false, true]) func whatADeviceHoldsBackStopsErasing(isHeld: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Studio", "iPhone", "Mac", "iPad")
        let studio = devices[0], phone = devices[1], mac = devices[2], pad = devices[3], stolen = await phone.id
        let photo = try #require(EntityID.random(kind: "photo"))
        try await studio.set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        try await mac.set(photo.description, "place", "Paris")
        try await studio.engine.delete(photo)
        try await studio.sync()
        let late = try await added(vault) { try await studio.engine.remove(await mac.id) }
        vault.store.hide { late.contains($0) }
        if isHeld { try await mac.engine.remove(stolen) } else { try await mac.sync() }
        for _ in 0..<2 { try await pad.sync(); try await mac.sync() }
        #expect(try await pad.value(photo.description, "place") == "Paris")
        vault.store.hide()
        #expect(try await studio.sync().heldFor == (isHeld ? [stolen] : []))
        if isHeld { try await studio.engine.trust(stolen) }
        #expect(try await pad.sync().heldFor == (isHeld ? [stolen] : []))
        for _ in 0..<3 {
            for device in [studio, phone, pad] { try await device.sync() }
            vault.clock.advance(days: 1.5)
        }
        if isHeld { try await pad.engine.trust(stolen) }
        try await vault.settle([studio, phone, pad])
        for device in [studio, phone, pad] { #expect(try await device.value(photo.description, "place") == "Paris", "\(device.name)") }
    }

    /// The iPad went back to a backup and holds edits. The person removes the
    /// stolen device on it.
    @Test func removingWorksAfterABackup() async throws {
        let vault = TestVault(), devices = try await vault.devices("Studio", "iPhone", "Mac", "iPad")
        let studio = devices[0], phone = devices[1], mac = devices[2], pad = devices[3], stolen = await phone.id
        let backup = try await pad.backup()
        try await pad.set("person:ada", "pad", "1")
        try await vault.settle(devices)
        try await studio.set("person:ada", "studio", "2")
        try await vault.settle([studio, phone, mac], rounds: 1)
        try await pad.restore(backup)
        let late = try await added(vault) { try await studio.engine.remove(await mac.id) }
        vault.store.hide { late.contains($0) }
        try await mac.engine.remove(stolen)
        vault.store.hide()
        let report = try await pad.sync()
        #expect(report.heldFor == [stolen] && report.isWaiting)
        try await pad.engine.remove(stolen)
        for _ in 0..<3 { try await pad.sync(); try await studio.sync() }
        try await expectSame([pad, studio])
    }

    // MARK: Joining and starting over

    /// A new device with entities of its own joins while the snapshot is
    /// damaged, and the device that wrote it is off.
    @Test(arguments: [false, true]) func aNewDeviceAsksForWhatsDamaged(keepingEdits: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        try await mac.set("person:ada", "note", "x")
        try await vault.settle(devices)
        try await mac.engine.writeSnapshot()
        try await vault.settle(devices, rounds: 4)
        #expect(vault.store.names("log").isEmpty)
        for name in vault.store.names("snap") where !name.hasSuffix("index") { vault.store.all[name]?[200] ^= 1 }
        let new = try vault.device("New")
        try await new.set("person:bob", "name", "Bob")
        try await vault.pair(new, via: phone, keepingEdits: keepingEdits)
        for _ in 0..<5 {
            vault.clock.advance(days: 1)
            for device in [phone, new] { try await device.sync() }
        }
        #expect(await new.engine.phase == .on)
        #expect(try await new.value("person:ada", "note") == "x")
        try await vault.settle([phone, new])
        #expect(try await phone.value("person:bob", "name") == (keepingEdits ? "Bob" : nil))
        try await expectSame([phone, new])
    }

    /// A photo that never went up is deleted, and the device starts over.
    @Test func nothingWaitsForAnErasedPhoto() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), phone = devices[1]
        let backup = try await phone.backup()
        try await phone.set("person:ada", "note", "x")
        try await phone.sync()
        try await phone.restore(backup)
        let photo = try #require(EntityID.random(kind: "photo"))
        try await phone.engine.attach(phone.file(1000), to: photo, as: "original")
        try await phone.engine.delete(photo)
        for _ in 0..<8 {
            for device in devices { try await device.sync(); _ = try await device.engine.uploadBlobs() }
            vault.clock.advance(days: 2)
        }
        #expect(try await phone.engine.blobsToUpload().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: phone.folder.appendingPathComponent("blobs").path).isEmpty)
    }

    /// The Mac removes the iPhone and erases a photo, while the person edits
    /// the photo on the iPhone and uses the code there. The Mac joins again.
    @Test(arguments: [false, true]) func whatALosingSideErasedStays(keepingEdits: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let photo = try #require(EntityID.random(kind: "photo"))
        try await mac.set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        let before = vault.store.all
        try await mac.engine.remove(await phone.id)
        try await mac.engine.delete(photo)
        for _ in 0..<3 { try await mac.sync() }
        #expect(try await mac.engine.main.isErased(photo))
        let after = vault.store.all
        vault.store.all = before
        try await phone.set(photo.description, "place", "Paris")
        try await phone.engine.recover(with: vault.code, keepingEdits: true)
        vault.store.all = after.merging(vault.store.all) { first, _ in first }
        try await phone.sync()
        await #expect(throws: SyncError.removed) { try await mac.sync() }
        try await vault.pair(mac, via: phone, keepingEdits: keepingEdits)
        for _ in 0..<5 { try await vault.settle(devices); vault.clock.advance(days: 1.5) }
        for device in devices { #expect(try await device.value(photo.description, "place") == "Paris", "\(device.name)") }
        try await expectSame(devices)
    }

    /// The store loses the log with a deletion that everyone has settled, and
    /// the iPhone starts over without it.
    @Test func startingOverBringsNothingErasedBack() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let photo = try #require(EntityID.random(kind: "photo"))
        try await mac.set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        try await mac.engine.writeSnapshot()
        try await vault.settle(devices)
        let old = Set(vault.store.names("log"))
        try await mac.engine.delete(photo)
        try await vault.settle(devices)
        #expect(try await phone.engine.main.isErased(photo))
        let backup = try await phone.backup(), deletion = Set(vault.store.names("log")).subtracting(old)
        try await phone.set("person:ada", "note", "x")
        try await phone.sync()
        try await phone.restore(backup)
        for name in deletion { vault.store.all[name] = nil }
        for _ in 0..<8 { try await phone.sync(); vault.clock.advance(days: 1.5) }
        for _ in 0..<5 { try await vault.settle(devices); vault.clock.advance(days: 1.5) }
        #expect(try await phone.value(photo.description, "place") == nil)
        try await expectSame(devices)
    }

    // MARK: Snapshots

    /// The iPad gets only the first part of the iPhone's snapshot, and one log
    /// that it covers is gone. The iPhone is removed before the Mac saw what it
    /// wrote last.
    @Test func halfASnapshotIsntForgotten() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let store = HookStore(vault.store), pad = try TestDevice("iPad", store, vault.clock)
        try await vault.pair(pad, via: mac)
        try await vault.settle([mac, phone, pad])
        let old = Set(vault.store.all.keys)
        var random = Seeded(5)
        try await phone.set("a:1", "note", "x")
        for id in ["b:1", "c:1"] {
            let noise = (0..<325_000).reduce(into: Data()) { result, _ in withUnsafeBytes(of: random.next()) { result.append(contentsOf: $0) } }
            try await phone.engine.edit(entityID(id)) { try $0.put(obj: .ROOT, key: "big", value: .Bytes(noise)) }
        }
        try await phone.sync()
        try await phone.engine.writeSnapshot()
        try await phone.sync()
        #expect(vault.store.names("snap").filter { !old.contains($0) && !$0.hasSuffix("index") }.count == 2)
        let logs = Set(vault.store.names("log")).subtracting(old)
        let first = try #require(logs.min { $0.split(separator: "/")[3] < $1.split(separator: "/")[3] })
        vault.store.all[first] = nil
        store.on(get: { name in if name.hasPrefix("snap/"), name.hasSuffix("/2") { throw Stopped() } })
        await #expect(throws: Stopped.self) { try await pad.sync() }
        store.on()
        #expect(try await pad.value("a:1", "note") == "x")
        let fresh = Set(vault.store.all.keys).subtracting(old)
        vault.store.hide { fresh.contains($0) }
        try await mac.engine.remove(await phone.id)
        vault.store.hide()
        for _ in 0..<5 { try await vault.settle([mac, pad]); vault.clock.advance(days: 1.5) }
        #expect(try await mac.value("a:1", "note") == "x")
        try await expectSame([mac, pad])
    }

    /// The Mac removes the iPhone and breaks before its snapshot was up. The
    /// iPad can't have what only the Mac had read, and says so.
    @Test func whatARemovedDeviceWroteIsReportedMissing() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2], id = await phone.id
        try await phone.set("person:ada", "note", "x")
        try await phone.sync()
        let old = Set(vault.store.all.keys)
        vault.store.keepHere { !old.contains($0) && $0.hasPrefix("snap/") }
        try await mac.engine.remove(id)
        vault.store.all = vault.store.all.filter { old.contains($0.key) || !$0.key.hasPrefix("snap/") }
        #expect(try await pad.sync().behind == [id])
        let new = try vault.device("New")
        await #expect(throws: SyncError.incomplete) { try await new.engine.recover(with: vault.code, keepingEdits: false) }
    }
}
