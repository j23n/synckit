import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// Stores that lose, damage or hold back objects, and devices that stop in
/// the middle of a recovery.
@Suite struct LossTests {
    // MARK: Recovery

    /// The app stops anywhere in a recovery, and the person starts again.
    @Test(arguments: [false, true]) func aRecoveryThatStoppedStartsAgain(afterwards: Bool) async throws {
        for writes in 0..<12 {
            let vault = TestVault()
            _ = try await vault.devices("Mac")
            let fresh = try vault.device("New")
            vault.store.stop(after: writes, afterwards: afterwards)
            let first = try? await fresh.engine.recover(with: vault.code, keepingEdits: false)
            vault.store.stop(after: nil)
            if first != nil { return }
            try await fresh.restart()
            guard await fresh.engine.phase == .off else { continue }
            try await fresh.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: true)
            let ring = try #require(await fresh.engine.keyring)
            #expect(Set(ring.devices.map(\.id)).isDisjoint(with: ring.removed.map(\.id)), "\(writes) writes")
            try await fresh.set("person:ada", "note", "after")
            try await fresh.sync()
            let last = try vault.device("Last")
            try await last.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: true)
            #expect(try await last.value("person:ada", "note") == "after", "\(writes) writes")
        }
    }

    /// The version arrives, but the call fails, and the person tries again at
    /// once.
    @Test func aRecoveryThatTimedOutStartsAgain() async throws {
        let vault = TestVault()
        _ = try await vault.devices("Mac")
        let store = HookStore(vault.store), fresh = try TestDevice("New", store, vault.clock)
        store.on(created: { name in if name.hasPrefix("keys/") { throw ObjectStoreError.unavailable(name) } })
        await #expect(throws: ObjectStoreError.self) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        store.on()
        try await fresh.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: true)
        try await fresh.set("person:ada", "note", "after")
        try await fresh.sync()
        let last = try vault.device("Last")
        try await last.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: true)
        #expect(try await last.value("person:ada", "note") == "after")
    }

    /// iCloud Drive keeps new files here until it has uploaded them. If the
    /// new device broke before, the vault would be empty.
    @Test func recoveringWaitsForItsSnapshot() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone")
        try await devices[0].set("person:ada", "note", "x")
        try await vault.settle(devices)
        let old = Set(vault.store.all.keys), fresh = try vault.device("New")
        vault.store.keepHere { !old.contains($0) }
        let recovery = Task { _ = try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        try await Task.sleep(for: .milliseconds(500))
        #expect(old.isSubset(of: vault.store.all.keys))
        #expect(vault.store.names("keys").allSatisfy(old.contains))
        for device in devices { try await device.sync() }
        vault.store.keepHere()
        try await recovery.value
        #expect(try await fresh.value("person:ada", "note") == "x")
    }

    /// The same for a device that starts over.
    @Test func startingOverWaitsForItsSnapshot() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac"), mac = devices[0], id = await mac.id
        let backup = try await mac.backup()
        try await mac.set("person:ada", "note", "x")
        try await mac.sync()
        try await mac.restore(backup)
        let old = Set(vault.store.all.keys)
        vault.store.keepHere { !old.contains($0) }
        for _ in 0..<3 { try await mac.sync() }
        #expect(old.isSubset(of: vault.store.all.keys))
        #expect(await mac.id == id)
        vault.store.keepHere()
        for _ in 0..<3 { try await mac.sync() }
        #expect(await mac.id != id)
        #expect(try await mac.value("person:ada", "note") == "x")
    }

    /// The store loses that snapshot before it's safe.
    @Test func startingOverWritesALostSnapshotAgain() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], id = await mac.id
        let backup = try await mac.backup()
        try await mac.set("person:ada", "note", "x")
        try await vault.settle(devices)
        try await mac.restore(backup)
        let old = Set(vault.store.all.keys)
        vault.store.keepHere { !old.contains($0) }
        try await mac.sync()
        vault.store.keepHere()
        for name in vault.store.names("snap") where !old.contains(name) { vault.store.all[name] = nil }
        for _ in 0..<4 {
            vault.clock.advance(days: 1.5)
            try await vault.settle(devices, rounds: 1)
        }
        #expect(await mac.id != id)
        try await mac.set("person:ada", "later", "y")
        try await vault.settle(devices)
        try await expectSame(devices)
        #expect(try await phone.value("person:ada", "later") == "y")
    }

    /// The newest version of the list of devices is damaged, and only the
    /// device that it added has written under it.
    @Test func recoveringStopsAtADamagedNewestVersion() async throws {
        let vault = TestVault(), mac = try await vault.first(), pad = try vault.device("iPad")
        try await vault.pair(pad, via: mac)
        try await pad.set("person:ada", "note", "x")
        try await pad.sync()
        let name = try #require(vault.store.names("keys").first { $0.split(separator: "/")[2] == "2" })
        vault.store.all[name]?[2000] ^= 1
        let fresh = try vault.device("New")
        await #expect(throws: SyncError.keyringIncomplete) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        vault.clock.advance(days: 8)
        try await mac.sync()
        try await fresh.engine.recover(with: vault.code, keepingEdits: false)
        #expect(try await fresh.value("person:ada", "note") == "x")
    }

    /// The only snapshot with a removed device's edits is damaged, and the
    /// device that wrote it stays off. The Mac has them too.
    @Test func aRemovedDevicesEditsArriveWithoutItsRemover() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "iPhone", "TV")
        let mac = devices[0], pad = devices[1], phone = devices[2], tv = devices[3]
        try await phone.set("person:ada", "note", "x")
        for _ in 0..<2 { for device in [phone, mac, pad] { try await device.sync() } }
        try await pad.engine.remove(await phone.id)
        try await vault.settle([mac, pad])
        for name in vault.store.names("snap") where !name.hasSuffix("index") { vault.store.all[name]?[200] ^= 1 }
        for _ in 0..<6 {
            vault.clock.advance(days: 1)
            for device in [mac, tv] { try await device.sync() }
        }
        #expect(try await tv.value("person:ada", "note") == "x")
    }

    /// One version is gone, and the store can't hand over the next.
    @Test(arguments: [true, false]) func recoveringStopsAtAVersionItCantFetch(isListed: Bool) async throws {
        let vault = TestVault()
        _ = try await vault.devices("Mac", "iPhone", "iPad")
        func number(_ name: String) -> Substring? { name.split(separator: "/").dropFirst(2).first }
        vault.store.all[try #require(vault.store.names("keys").first { number($0) == "2" })] = nil
        let store = HookStore(vault.store), fresh = try TestDevice("New", store, vault.clock), before = vault.store.names("keys")
        store.on(get: { name in
            if name.hasPrefix("keys/"), name.split(separator: "/")[2] == "3" { throw isListed ? ObjectStoreError.unavailable(name) : .notFound(name) }
        })
        await #expect(throws: (any Error).self) { try await fresh.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: true) }
        #expect(vault.store.names("keys") == before)
    }

    @Test func noConnectionIsntAWrongCode() async throws {
        let vault = TestVault()
        _ = try await vault.devices("Mac")
        let store = HookStore(vault.store), fresh = try TestDevice("New", store, vault.clock), first = Once()
        store.on(get: { name in if name.hasPrefix("keys/"), !first.take() { throw ObjectStoreError.unavailable(name) } })
        await #expect(throws: ObjectStoreError.self) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
    }

    enum Damage: CaseIterable { case junk, signature, missing }

    /// Version 2 of 3 is damaged. Recovery says so, a device puts it back
    /// within two weeks, and then a new device can join.
    @Test(arguments: Damage.allCases) func aDamagedVersionIsPutBack(_ damage: Damage) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "Studio")
        let name = try #require(vault.store.names("keys").first { $0.split(separator: "/")[2] == "2" }), whole = try #require(vault.store.all[name])
        switch damage {
        case .junk: vault.store.all[name] = Data("junk".utf8)
        case .missing: vault.store.all[name] = nil
        case .signature:
            var signed = try Wire.decode(Keyring.Signed.self, from: whole)
            signed.signatures.mldsa[100] ^= 1
            vault.store.all[name] = try Wire.encode(signed)
        }
        let fresh = try vault.device("New")
        await #expect(throws: SyncError.keyringIncomplete) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        for _ in 0..<2 {
            vault.clock.advance(days: 8)
            try await vault.settle(devices, rounds: 1)
        }
        #expect(vault.store.all[name] == whole)
        try await vault.pair(fresh, via: devices[0])
        try await expectSame(devices + [fresh])
    }

    // MARK: Snapshots and markers

    /// The logs that a damaged snapshot covers are gone. The Mac has all of it.
    @Test func aDamagedSnapshotIsReplaced() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0]
        try await mac.set("person:ada", "note", "x")
        try await vault.settle(devices)
        try await mac.engine.writeSnapshot()
        try await vault.settle(devices, rounds: 4)
        #expect(vault.store.names("log").isEmpty)
        for name in vault.store.names("snap") where !name.hasSuffix("index") { vault.store.all[name]?[200] ^= 1 }
        let new = try vault.device("New")
        try await vault.pair(new, via: mac)
        for _ in 0..<10 {
            vault.clock.advance(days: 1)
            try await vault.settle(devices + [new], rounds: 1)
        }
        try await expectSame(devices + [new])
        let last = try vault.device("Last")
        try await last.engine.recover(with: vault.code, keepingEdits: false)
        #expect(try await last.value("person:ada", "note") == "x")
    }

    /// The Mac goes back to a backup, and its snapshot in the store is damaged
    /// or gone. It has all of it itself.
    @Test(arguments: [true, false], [false, true]) func startingOverGoesOnWithoutTheSnapshot(isGone: Bool, isAlone: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        try await phone.set("person:ada", "phone", "1")
        try await vault.settle(devices)
        if isAlone { try await mac.engine.remove(await phone.id) }
        let all = isAlone ? [mac] : devices
        try await mac.engine.writeSnapshot()
        try await vault.settle(all)
        let backup = try await mac.backup()
        try await mac.set("person:ada", "note", "x")
        try await vault.settle(all)
        try await mac.restore(backup)
        for name in vault.store.names("snap") where !name.hasSuffix("index") {
            if isGone { vault.store.all[name] = nil } else { vault.store.all[name]?[200] ^= 1 }
        }
        var isWaiting = true
        for _ in 0..<14 {
            isWaiting = try await mac.sync().isWaiting
            if !isAlone { try await phone.sync() }
            vault.clock.advance(days: 1.5)
        }
        #expect(!isWaiting)
        try await mac.set("person:ada", "later", "y")
        try await vault.settle(all)
        try await expectSame(all)
        #expect(try await mac.value("person:ada", "phone") == "1")
    }

    @Test func aDeviceThatOnlySyncsIsntQuiet() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone")
        for _ in 0..<20 {
            vault.clock.advance(days: 1)
            for device in devices { #expect(try await device.sync().quietDevices.isEmpty) }
        }
    }

    /// The Mac's app is newer and raised the format, but that version lost.
    /// What the Mac wrote under it still follows other rules.
    @Test func aNewerFormatsLogIsntRead() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad"), mac = devices[0], pad = devices[1], id = await mac.id
        let ring = try #require(await mac.engine.keyring), keys = try #require(await mac.engine.keys), before = try #require(await pad.engine.state.applied[id])
        try await vault.pair(try vault.device("New"), via: pad)
        let winner = try #require(await pad.engine.keyring)
        var raised = ring
        repeat { raised = try ring.child(signer: id, keys: keys, now: vault.clock.now) { payload, _ in payload.format = 2 } } while raised.id.hex < winner.id.hex
        struct FutureLog: Encodable {
            struct Operation: Encodable { var entity = "person:ada", future = "x" }
            var after: [String: Int] = [:], operations = [Operation()]
        }
        let name = "log/\(id)/\(before + 1)/\(UUID().uuidString.lowercased())", objects = VaultStore(base: vault.store, vault: ring.vault)
        try await objects.create(raised.name, raised.object)
        try await objects.create(name, SyncEngine.seal(Wire.compress(Wire.encode(FutureLog())), name: name, keys, raised))
        let report = try await pad.sync()
        #expect(report.needsNewerApp)
        #expect(await pad.engine.state.applied[id] == before)
    }

    // MARK: Blobs

    private func withPhoto(_ store: HookStore, _ vault: TestVault) async throws -> (mac: TestDevice, photo: BlobReference) {
        let mac = try TestDevice("Mac", store, vault.clock)
        try await mac.engine.start(savedCode: vault.code)
        let photo = try await mac.engine.attach(mac.file(1000), to: entityID("album:a"), as: "cover")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await mac.sync()
        return (mac, photo)
    }

    /// The store lost the photo. This store doesn't know what's safe, so it
    /// says that everything is.
    @Test func aFileStaysWhenTheStoreLostIt() async throws {
        let vault = TestVault(), (mac, photo) = try await withPhoto(HookStore(vault.store), vault)
        for name in vault.store.names("blob") { vault.store.all[name] = nil }
        #expect(try await mac.engine.evict(photo) == false)
        #expect(mac.engine.isOnDevice(photo))
        try await mac.engine.uploadBlobs()
        #expect(try await mac.engine.evict(photo))
        #expect(try await mac.blob(photo) == content(1000, seed: 1))
    }

    /// The app frees space while a sync sends the photo again.
    @Test func aFileStaysWhileItsRepaired() async throws {
        let vault = TestVault(), store = HookStore(vault.store), (mac, photo) = try await withPhoto(store, vault), phone = try vault.device("iPhone")
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        for name in vault.store.names("blob") { vault.store.all[name]?[100] ^= 1 }
        await #expect(throws: SyncError.self) { try await phone.engine.download(photo) }
        vault.clock.advance(days: 1.5)
        try await phone.sync()
        store.on(delete: { name in if name.hasPrefix("blob/") { _ = try? await mac.engine.evict(photo) } })
        try await mac.sync()
        store.on()
        try await mac.engine.uploadBlobs()
        #expect(mac.engine.isOnDevice(photo))
        #expect(try await phone.blob(photo) == content(1000, seed: 1))
    }

    /// Nobody has 256 of the photos any more. The one that the Mac has is
    /// asked for all the same.
    @Test func manyLostFilesDontHideOne() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        var photos: [BlobReference] = []
        for number in 0..<256 {
            let lost = try #require(BlobReference("00000000-0000-4000-8000-000000000000/\(UUID().uuidString.lowercased())/5/\(String(repeating: "a", count: 64))"))
            try await mac.set("album:\(number)", "blob.cover", lost.description)
            photos.append(lost)
        }
        let photo = try await mac.engine.attach(mac.file(10), to: entityID("album:a"), as: "cover")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await vault.settle(devices)
        for name in vault.store.names("blob") { vault.store.all[name] = nil }
        for photo in photos + [photo] { _ = try? await phone.engine.download(photo) }
        for _ in 0..<5 {
            vault.clock.advance(days: 1.5)
            try await vault.settle([phone, mac])
            _ = try? await mac.engine.uploadBlobs()
        }
        #expect(try await phone.blob(photo) == content(10, seed: 1))
    }

    /// Otherwise nobody would know of the file once this device went back to
    /// before the edit.
    @Test func aFileGoesUpAfterItsEdit() async throws {
        let vault = TestVault(), mac = try await vault.first()
        try await mac.engine.attach(mac.file(1000), to: entityID("album:a"), as: "cover")
        #expect(try await mac.engine.uploadBlobs() == 0)
        #expect(vault.store.names("blob").isEmpty)
        vault.store.stop(after: 0)
        _ = try? await mac.sync()
        vault.store.stop(after: nil)
        #expect(try await mac.engine.uploadBlobs() == 0)
        try await mac.sync()
        #expect(try await mac.engine.uploadBlobs() == 1)
    }

    /// Devices repair, drop, delete and bring back the same photo.
    @Test func whoeverHasAFileKeepsItForAll() async throws {
        for seed in 1...6 {
            var random = Seeded(seed)
            let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), album = entityID("album:a")
            let photo = try await devices[0].engine.attach(devices[0].file(1000), to: album, as: "cover")
            try await devices[0].sync()
            try await devices[0].engine.uploadBlobs()
            try await vault.settle(devices)
            for device in devices { try await device.engine.download(photo) }
            func refer(_ device: TestDevice, _ id: EntityID) async throws {
                try await device.engine.edit(id) { try $0.put(obj: .ROOT, key: "blob.cover", value: .String(photo.description)) }
            }
            for _ in 0..<30 {
                guard let device = devices.randomElement(using: &random) else { continue }
                switch Int.random(in: 0..<8, using: &random) {
                case 0: try await device.engine.evict(photo)
                case 1: _ = try? await device.engine.download(photo)
                case 2: try await device.engine.edit(album) { try $0.delete(obj: .ROOT, key: "blob.cover") }
                case 3: try await refer(device, album)
                case 4: _ = try? await device.engine.uploadBlobs()
                case 5: vault.clock.advance(days: 1.2)
                default: try await device.sync()
                }
            }
            try await refer(devices[0], entityID("album:b"))
            guard devices.contains(where: { $0.engine.isOnDevice(photo) }) else { continue }
            for _ in 0..<4 {
                try await vault.settle(devices, rounds: 1)
                for device in devices { _ = try? await device.engine.uploadBlobs() }
                vault.clock.advance(days: 1.5)
            }
            for device in devices { #expect((try? await device.blob(photo)) == content(1000, seed: 1), "seed \(seed)") }
        }
    }

    /// The store doesn't list a chunk yet when the blob is collected.
    @Test func aChunkThatIsListedLateIsCollected() async throws {
        let vault = TestVault(), mac = try await vault.first(), photo = entityID("album:a")
        try await mac.engine.attach(content(5_000_000, seed: 1), to: photo, as: "x")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        #expect(vault.store.names("blob").count == 3)
        try await mac.set("album:a", "blob.x", nil)
        vault.store.hide { $0.hasPrefix("blob/") && $0.hasSuffix("/2") }
        try await mac.sync()
        try await mac.sync()
        vault.store.hide()
        for _ in 0..<20 { try await mac.sync(); vault.clock.advance(days: 5) }
        #expect(vault.store.names("blob").isEmpty, "\(vault.store.names("blob"))")
    }

    /// 64 chunks and the list of their hashes are 65 objects, more than one
    /// sync guesses.
    @Test(arguments: [63, 64, 65]) func aBigBlobIsForgottenEverywhere(chunks: Int) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0]
        let reference = await BlobReference(writer: mac.id, random: UUID().uuidString.lowercased(), size: chunks * BlobReference.chunkSize, chunkHashes: [Data(count: 32)])
        try await mac.set("album:a", "blob.x", reference.description)
        try await vault.settle(devices)
        try await mac.set("album:a", "blob.x", nil)
        for _ in 0..<12 { try await vault.settle(devices, rounds: 1); vault.clock.advance(days: 2) }
        for device in devices { #expect(try await device.engine.main.droppedBlobs().isEmpty, "\(device.name)") }
    }

    /// Another device deleted their objects already. This one asks for only a
    /// few of them in each sync, but its files go at once.
    @Test func manyPhotosFreeTheirSpaceAtOnce() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        var photos: [BlobReference] = []
        for number in 0..<250 { photos.append(try await mac.engine.attach(content(100, seed: UInt8(number)), to: entityID("album:a"), as: "\(number)")) }
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await phone.sync()
        for photo in photos { try await phone.engine.download(photo) }
        try await mac.engine.delete(entityID("album:a"))
        try await mac.sync()
        vault.store.all = vault.store.all.filter { !$0.key.hasPrefix("blob/") }
        for _ in 0..<2 { try await phone.sync(); try await mac.sync() }
        for photo in photos {
            let isThere = phone.engine.isOnDevice(photo)
            #expect(!isThere)
        }
        for _ in 0..<4 { try await phone.sync() }
        #expect(try await phone.engine.main.droppedBlobs().isEmpty)
    }

    /// The person undoes the deletion of a photo while its objects are being
    /// deleted. This device had the file.
    @Test func anUndoWhileABlobIsCollectedKeepsIt() async throws {
        let vault = TestVault(), hook = HookStore(vault.store), mac = try TestDevice("Mac", hook, vault.clock), id = entityID("album:a")
        try await mac.engine.start(savedCode: vault.code)
        let photo = try await mac.engine.attach(content(100, seed: 7), to: id, as: "x")
        for _ in 0..<2 { try await mac.sync(); try await mac.engine.uploadBlobs() }
        try await mac.set("album:a", "blob.x", nil)
        let once = Once()
        hook.on(delete: { name in if name.contains("blob/"), once.take() { try await mac.set("album:a", "blob.x", photo.description) } })
        for _ in 0..<4 { try await mac.sync(); try await mac.engine.uploadBlobs(); vault.clock.advance(days: 1) }
        #expect(once.take() == false)
        #expect(try await mac.value("album:a", "blob.x") == photo.description)
        #expect(try await mac.blob(photo) == content(100, seed: 7))
    }

    /// Two photos are being collected. While the first one's objects go, the
    /// person takes back the deletion of the second, whose only copy is in the
    /// store.
    @Test func anUndoWhileAnotherBlobIsCollectedKeepsIt() async throws {
        let vault = TestVault(), store = HookStore(vault.store), mac = try TestDevice("Mac", store, vault.clock)
        try await mac.engine.start(savedCode: vault.code)
        var photos: [BlobReference] = []
        for number in 0..<2 { photos.append(try await mac.engine.attach(mac.file(1000, seed: UInt8(number + 1)), to: entityID("album:\(number)"), as: "cover")) }
        try await mac.sync(); try await mac.engine.uploadBlobs(); try await mac.sync()
        for photo in photos { #expect(try await mac.engine.evict(photo)) }
        for number in 0..<2 { try await mac.set("album:\(number)", "blob.cover", nil) }
        let once = Once(), all = photos
        store.on(delete: { name in
            guard name.hasPrefix("blob/"), once.take() else { return }
            // The other one.
            let index = name.contains(all[0].objectPrefix.dropFirst(5)) ? 1 : 0
            try await mac.set("album:\(index)", "blob.cover", all[index].description)
        })
        try await mac.sync()
        store.on()
        let index = try await mac.value("album:0", "blob.cover") == nil ? 1 : 0
        #expect(try await mac.value("album:\(index)", "blob.cover") != nil)
        #expect(try await mac.blob(photos[index]).count == 1000)
    }
}
