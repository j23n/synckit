import Foundation
import Testing
@testable import SyncKit

/// What several steps, some of them stopped halfway, add up to.
@Suite struct StoppedTests {
    /// A lost log with an edit of a deleted photo shows up after one device
    /// erased it, and before the others did.
    @Test func aLateEditOfAnErasedEntityDividesNobody() async throws {
        let vault = TestVault(), photo = try #require(EntityID.random(kind: "photo"))
        let devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        try await phone.set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        let backup = try await phone.backup(), oldID = await phone.id, known = Set(vault.store.all.keys)
        try await phone.set(photo.description, "place", "Paris")
        try await phone.sync()
        let lost = Set(vault.store.names("log").filter { $0.contains(oldID) && !known.contains($0) })
        #expect(!lost.isEmpty)
        try await phone.restore(backup)
        vault.store.hide { lost.contains($0) }
        try await phone.sync()
        try await vault.settle(devices)
        try await mac.engine.delete(photo)
        for device in [mac, phone, pad, mac] { try await device.sync() }
        vault.store.hide()
        for _ in 0..<6 {
            try await vault.settle(devices, rounds: 2)
            vault.clock.advance(days: 20)
        }
        let new = try vault.device("New")
        try await vault.pair(new, via: phone)
        try await expectSame(devices + [new])
    }

    @Test func oneDeletionTakesOneSnapshot() async throws {
        let vault = TestVault(), photo = try #require(EntityID.random(kind: "photo"))
        let devices = try await vault.devices("A", "B", "C", "D")
        try await devices[0].set(photo.description, "x", "y")
        try await vault.settle(devices)
        for _ in 0..<8 {
            vault.clock.advance(days: 1.1)
            try await vault.settle(devices, rounds: 1)
        }
        var seen = Set(vault.store.names("snap").filter { $0.hasSuffix("index") })
        let before = seen.count
        try await devices[0].engine.delete(photo)
        for _ in 0..<12 {
            try await vault.settle(devices, rounds: 1)
            vault.clock.advance(days: 1.1)
            seen.formUnion(vault.store.names("snap").filter { $0.hasSuffix("index") })
        }
        #expect(seen.count - before <= 1)
        for device in devices { #expect(try await device.engine.main.isErased(photo)) }
    }

    /// A device writes a photo and frees its own copy, and learns only then
    /// that it was removed before.
    @Test func aPhotoOfADeviceThatWasRemovedIsNotLost() async throws {
        let vault = TestVault(), photo = try #require(EntityID.random(kind: "photo"))
        let devices = try await vault.devices("Mac", "Old"), mac = devices[0], old = devices[1]
        let before = vault.store.all
        try await mac.engine.remove(await old.id)
        let after = vault.store.all
        vault.store.all = before
        let reference = try await old.engine.attach(old.file(100), to: photo, as: "original")
        try await old.sync()
        try await old.engine.uploadBlobs()
        #expect(try await old.engine.evict(reference) == false)
        vault.store.all = after.merging(vault.store.all) { first, _ in first }
        try await mac.sync()
        vault.clock.advance(days: 31)
        try await mac.sync()
        await #expect(throws: SyncError.removed) { try await old.sync() }
        try await vault.pair(old, via: mac, keepingEdits: true)
        try await vault.settle(devices)
        try await old.engine.uploadBlobs()
        try await vault.settle(devices)
        _ = try await mac.engine.download(reference)
    }

    /// A removal stops anywhere, and then the Mac is lost too.
    @Test(arguments: [false, true]) func aRemovalThatStoppedLeavesEnoughToRecover(afterwards: Bool) async throws {
        for writes in 0..<8 {
            let vault = TestVault()
            let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
            for index in 0..<66 {
                try await phone.set("person:ada", "n", "\(index)")
                try await phone.sync()
            }
            try await vault.settle(devices)
            vault.store.stop(after: writes, afterwards: afterwards)
            _ = try? await mac.engine.remove(await phone.id)
            vault.store.stop(after: nil)
            let fresh = try vault.device("New")
            try await fresh.engine.recover(with: vault.code, keepingEdits: false)
            #expect(try await fresh.value("person:ada", "n") == "65", "stopped at \(writes)")
        }
    }

    /// The same for a device that takes a new ID after a backup.
    @Test(arguments: [false, true]) func startingOverThatStoppedLeavesEnoughToRecover(afterwards: Bool) async throws {
        for writes in 0..<8 {
            let vault = TestVault(), mac = try await vault.first()
            let backup = try await mac.backup()
            try await mac.set("person:ada", "name", "Newer")
            try await mac.sync()
            try await mac.restore(backup)
            vault.store.stop(after: writes, afterwards: afterwards)
            _ = try? await mac.sync()
            vault.store.stop(after: nil)
            let fresh = try vault.device("New")
            try await fresh.engine.recover(with: vault.code, keepingEdits: false)
            #expect(try await fresh.value("person:ada", "name") == "Newer", "stopped at \(writes)")
        }
    }
}
