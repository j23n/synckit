import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// What a stolen device that runs modified software can put into the data, and
/// what's left of it once the device is removed.
@Suite struct HostileDataTests {
    static func uuid() -> String { UUID().uuidString.lowercased() }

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
}
