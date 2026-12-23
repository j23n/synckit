import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// Edits that only an unusual chain of events could lose.
@Suite struct RareLossTests {
    /// The Mac goes back to a backup from before its last log. The iPhone has
    /// read that log, and the store shows what the iPhone wrote only while the
    /// Mac is removing the iPad. The person can try again.
    @Test(arguments: 0..<24) func aRestoredDeviceCanRemoveAnother(shownAt: Int) async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var left: Int
            init(_ left: Int) { self.left = left }
            func isLate() -> Bool { lock.withLock { left -= 1; return left >= 0 } }
        }
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1]
        let backup = try await mac.backup(), before = Set(vault.store.all.keys)
        try await mac.set("person:ada", "mac", "x")
        try await mac.sync()
        try await phone.sync()
        try await phone.set("person:ada", "phone", "x")
        try await phone.sync()
        try await mac.restore(backup)
        let late = Set(vault.store.all.keys).subtracting(before), counter = Counter(shownAt)
        vault.store.hide { late.contains($0) && counter.isLate() }
        do { try await mac.engine.remove(await devices[2].id) } catch SyncError.notReady {}
        vault.store.hide()
        try await mac.sync()
        if await mac.engine.devices().contains(where: { $0.name == "iPad" }) { try await mac.engine.remove(await devices[2].id) }
        try await vault.settle([mac, phone])
        #expect(Set(await mac.engine.devices().map(\.name)) == ["Mac", "iPhone"])
        for device in [mac, phone] {
            for field in ["mac", "phone"] { #expect(try await device.value("person:ada", field) == "x", "\(device.name)") }
        }
    }

    /// The iPhone goes back to a backup. Meanwhile, the Mac deleted a photo
    /// without knowing the iPhone's edit of it. The photo is as it was, but
    /// the app has to hear that somebody deleted it.
    @Test func aRestoredDeviceReportsWhoDeletedWhatIsBack() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let photo = try #require(EntityID.random(kind: "photo"))
        try await mac.set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        try await phone.set(photo.description, "place", "Paris")
        try await phone.sync()
        let backup = try await phone.backup()
        try await phone.set("person:ada", "phone", "x")
        try await phone.sync()
        try await mac.engine.delete(photo)
        try await mac.sync()

        try await phone.restore(backup)
        try await phone.engine.handled(phone.engine.unhandledChanges())
        let report = try await phone.sync()
        #expect(try await phone.value(photo.description, "place") == "Paris")
        #expect(try await phone.engine.revival(of: photo)?.deletedOn == mac.id)
        #expect(report.changed.contains(photo))
    }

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

    // MARK: What another device has read

    /// The Mac deletes a photo. The iPhone, which doesn't know, writes a
    /// caption. The Studio reads both and removes the iPhone. The Mac sees the
    /// removal and the Studio's marker before the Studio's snapshot, which has
    /// the caption.
    @Test func aRemovedDevicesLastEditStopsErasing() async throws {
        let vault = TestVault(), devices = try await vault.devices("Studio", "iPhone", "Mac")
        let studio = devices[0], phone = devices[1], mac = devices[2]
        let photo = try #require(EntityID.random(kind: "photo"))
        let reference = try await phone.engine.attach(phone.file(1000), to: photo, as: "original")
        try await phone.sync()
        try await phone.engine.uploadBlobs()
        try await vault.settle(devices)
        _ = try await mac.blob(reference)
        try await phone.set(photo.description, "caption", "Rome")
        try await phone.sync()
        try await studio.sync()
        #expect(try await studio.value(photo.description, "caption") == "Rome")
        try await mac.engine.delete(photo)
        let before = Set(vault.store.all.keys)
        // Its log goes up, but it hasn't seen the iPhone's last one.
        let id = await phone.id, last = await phone.engine.state.applied[id] ?? 0
        vault.store.hide { $0.hasPrefix("log/") && $0.contains("/\(id)/\(last)/") || ($0.hasPrefix("seen/") && $0.contains("/\(id)/")) }
        try await mac.sync()
        vault.store.hide()
        #expect(vault.store.names("log").contains { !before.contains($0) })
        try await studio.sync()
        #expect(try await studio.value(photo.description, "caption") == "Rome")
        let some = Set(vault.store.all.keys)
        try await studio.engine.remove(id)
        try await studio.sync()
        #expect(try await studio.value(photo.description, "caption") == "Rome")
        // The big snapshot shows later than the small objects.
        let late = Set(vault.store.names("snap")).subtracting(some)
        #expect(!late.isEmpty)
        vault.store.hide { late.contains($0) }
        try await mac.sync()
        vault.store.hide()
        for _ in 0..<4 {
            try await vault.settle([studio, mac])
            vault.clock.advance(days: 1.5)
        }
        for device in [studio, mac] {
            #expect(try await device.value(photo.description, "caption") == "Rome", "\(device.name)")
        }
        #expect(try await studio.blob(reference) == content(1000, seed: 1))
    }

    /// The Mac deletes a photo and writes a snapshot. The iPad can download only
    /// the snapshot's first part, not the rest nor the Mac's log. The iPhone is
    /// off and has a caption it hasn't sent.
    @Test func halfASnapshotErasesNothing() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let store = HookStore(vault.store), pad = try TestDevice("iPad", store, vault.clock)
        try await vault.pair(pad, via: mac)
        let photo = try #require(EntityID.random(kind: "a-photo"))
        try await mac.set(photo.description, "place", "Rome")
        var random = Seeded(5)
        for id in ["b:1", "c:1"] {
            let noise = (0..<325_000).reduce(into: Data()) { result, _ in withUnsafeBytes(of: random.next()) { result.append(contentsOf: $0) } }
            try await mac.engine.edit(entityID(id)) { try $0.put(obj: .ROOT, key: "big", value: .Bytes(noise)) }
        }
        try await vault.settle([mac, phone, pad])
        try await phone.set(photo.description, "caption", "Holiday")
        let old = Set(vault.store.all.keys)
        try await mac.engine.delete(photo)
        try await mac.sync()
        try await mac.engine.writeSnapshot()
        try await mac.sync()
        let new = Set(vault.store.all.keys).subtracting(old)
        #expect(new.filter { $0.hasPrefix("snap/") }.count == 3)
        store.on(get: { name in if new.contains(name), name.hasPrefix("log/") || name.hasSuffix("/2") { throw ObjectStoreError.unavailable(name) } })
        try await pad.sync()
        #expect(try await !pad.engine.main.isErased(photo))
        store.on()
        for _ in 0..<4 {
            try await vault.settle([pad, phone, mac])
            vault.clock.advance(days: 1.5)
        }
        for device in [mac, phone, pad] {
            #expect(try await device.value(photo.description, "caption") == "Holiday", "\(device.name)")
        }
    }

    /// The iPhone misses a photo, and the store can't hand over another chunk
    /// of it to the Mac, which has the file. The Mac should still sync.
    @Test func aChunkThatCantBeFetchedStopsNoSync() async throws {
        let vault = TestVault(), phone = try vault.device("iPhone"), store = HookStore(vault.store), mac = try TestDevice("Mac", store, vault.clock)
        try await mac.engine.start(savedCode: vault.code)
        try await vault.pair(phone, via: mac)
        let photo = try #require(EntityID.random(kind: "photo"))
        let reference = try await mac.engine.attach(mac.file(BlobReference.chunkSize + 10), to: photo, as: "original")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await vault.settle([mac, phone])
        let names = vault.store.names("blob")
        vault.store.all[try #require(names.first { $0.hasSuffix("/2") })] = nil
        for _ in 0..<3 {
            await #expect(throws: (any Error).self) { _ = try await phone.blob(reference) }
            try await phone.sync()
            vault.clock.advance(days: 1.5)
        }
        store.on(get: { if $0.hasSuffix("/1"), $0.hasPrefix("blob/") { throw ObjectStoreError.unavailable($0) } })
        for _ in 0..<3 {
            await #expect(throws: Never.self) { try await mac.sync() }
            vault.clock.advance(days: 1.5)
        }
    }

    /// The Mac's snapshot waits while it holds its edits back. After a day it
    /// gives it up, but it still goes up later, and then counts as the newest
    /// before it's safe in the store.
    @Test func aSnapshotThatWasGivenUpIsntCountedOn() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        try await mac.set("person:ada", "note", "x")
        try await mac.sync()
        try await vault.settle(devices)
        try await mac.engine.writeSnapshot()
        let written = try #require(await mac.engine.state.writing)
        // The iPhone and the iPad: one removes the other, void.
        let before = vault.store.all
        try await phone.engine.remove(await pad.id)
        let removal = vault.store.all.filter { before[$0.key] == nil && $0.key.hasPrefix("keys/") }
        vault.store.all = before
        try await pad.engine.remove(await phone.id)
        vault.store.all.merge(removal) { first, _ in first }
        let report = try await mac.sync()
        #expect(!report.heldFor.isEmpty || report.isKeyringDisputed)
        vault.clock.advance(days: 1.5)
        for _ in 0..<2 { try await mac.sync(); vault.clock.advance(days: 1.5) }
        #expect(await mac.engine.state.writing == nil)
        #expect(try await mac.engine.main.isOutgoing(prefix: written.name) == false)
    }

    /// Two devices each put much into the same entity.
    @Test func twoBigEditsOfOneEntityDontBlockTheLogs() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        var random = Seeded(5)
        for device in devices { await device.engine.limitDocuments(to: 1_000_000) }
        for (device, key) in [(mac, "m"), (phone, "p")] {
            let noise = (0..<100_000).reduce(into: Data()) { result, _ in withUnsafeBytes(of: random.next()) { result.append(contentsOf: $0) } }
            try await device.engine.edit(entityID("doc:1")) { try $0.put(obj: .ROOT, key: key, value: .Bytes(noise)) }
        }
        try await vault.settle(devices)
        try await mac.engine.delete(entityID("doc:1"))
        try await vault.settle(devices)
        try await mac.set("person:ada", "note", "x")
        try await vault.settle(devices)
        #expect(try await phone.value("person:ada", "note") == "x")
        try await expectSame(devices)
    }

    /// The iPhone's database goes back to a backup, and it's offline, as iCloud
    /// Drive allows: it works on what it had downloaded by then, and what it
    /// writes goes up later. Its log from before had been read by the Mac and
    /// deleted.
    @Test(arguments: 1...3) func goingBackWhileOfflineLosesNoEdit(edits: Int) async throws {
        let vault = TestVault(), mac = try await vault.first(), store = SwitchStore(vault.store), phone = try TestDevice("iPhone", store, vault.clock)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        try await mac.engine.writeSnapshot()
        try await vault.settle([mac, phone])
        let backup = try await phone.backup(), then = vault.store.all
        try await phone.set("person:ada", "before", "x")
        try await phone.sync()
        try await mac.sync()
        try await mac.engine.writeSnapshot()
        for _ in 0..<2 { try await mac.sync() }
        #expect(vault.store.names("log").isEmpty)
        #expect(try await mac.value("person:ada", "before") == "x")
        try await phone.restore(backup)
        store.goOffline(with: then)
        for number in 0..<edits {
            try await phone.set("doc:\(number)", "after", "y")
            try await phone.sync()
        }
        store.goOnline()
        for _ in 0..<8 {
            for device in [phone, mac] { try await device.sync() }
            vault.clock.advance(days: 1.5)
        }
        #expect(try await phone.value("person:ada", "before") == "x")
        for number in 0..<edits { #expect(try await mac.value("doc:\(number)", "after") == "y", "edit \(number) of \(edits)") }
        try await expectSame([mac, phone])
    }

    /// The person changes the recovery code on the iPhone. The Mac doesn't see
    /// that, and the person recovers the vault on it with the old code and adds a
    /// photo. The iPhone's side wins. The person adds the Mac again on the
    /// iPhone, and says on the Mac that the iPhone stays.
    @Test func aPhotoFromALosingSideCanBeRead() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let before = vault.store.all
        try await mac.engine.recover(with: vault.code, keepingEdits: true)
        let photo = try #require(EntityID.random(kind: "photo"))
        let reference = try await mac.engine.attach(mac.file(1000), to: photo, as: "original")
        try await mac.sync()
        #expect(try await mac.engine.uploadBlobs() == 1)
        let macs = vault.store.all
        vault.store.all = before
        try await phone.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        vault.store.all.merge(macs) { first, _ in first }
        try await phone.sync()
        do { #expect(try await mac.sync().isLeftOut) } catch SyncError.removed {}
        try await vault.pair(mac, via: phone, keepingEdits: true)
        for round in 0..<12 {
            for device in devices {
                for id in try await device.sync().heldFor { try await device.engine.trust(id) }
                do { try await device.engine.uploadBlobs() } catch is SyncError {}
                for blob in try await device.engine.blobsElsewhere() { _ = try? await device.engine.download(blob) }
            }
            vault.clock.advance(days: round == 8 ? 31 : 1.5)
        }
        for device in devices { #expect(await device.engine.state.heldFor.isEmpty) }
        #expect(try await phone.engine.blobs(of: photo)["original"] == reference)
        let withheld = await mac.engine.keyring?.withheld.values.map { $0 } ?? [], id = await mac.id
        #expect(!withheld.contains { $0.contains(id) }, "the Mac withholds a key from itself")
        // The Mac counts the photo as safe in the store. This may free the
        // only copy that anyone else could get.
        _ = try await mac.engine.evict(reference)
        #expect(try await phone.blob(reference) == content(1000, seed: 1))
    }
}

extension SyncEngine {
    func limitDocuments(to size: Int) { main.largestDocument = size }
    func limitHistories(edited: UInt64, merged: UInt64? = nil) {
        main.edited.entries = edited
        main.merged.entries = merged ?? 2 * edited
    }
}

/// A store that a device can use offline: it has a copy, and what's written
/// goes up once it's online, unless the name is taken.
final class SwitchStore: ObjectStore, @unchecked Sendable {
    let base: MemoryStore
    private let lock = NSLock()
    private var copy: MemoryStore?
    private var deleted: Set<String> = [], created: Set<String> = []
    init(_ base: MemoryStore) { self.base = base }
    private var current: MemoryStore { lock.withLock { copy ?? base } }
    func goOffline(with objects: [String: Data]) {
        let new = MemoryStore()
        new.all = objects
        lock.withLock { copy = new }
    }
    func goOnline() {
        lock.withLock {
            guard let copy else { return }
            for name in deleted { base.all[name] = nil }
            for name in created where base.all[name] == nil { base.all[name] = copy.all[name] }
            self.copy = nil
        }
    }
    func list(_ prefix: String) async throws -> [String] { try await current.list(prefix) }
    func get(_ name: String) async throws -> Data { try await current.get(name) }
    func create(_ name: String, _ data: Data) async throws {
        try await current.create(name, data)
        lock.withLock { if copy != nil { created.insert(name); deleted.remove(name) } }
    }
    func delete(_ name: String) async throws {
        try await current.delete(name)
        lock.withLock { if copy != nil { deleted.insert(name); created.remove(name) } }
    }
    func isStored(_ name: String) async throws -> Bool { lock.withLock { copy == nil } && base.all[name] != nil }
}
