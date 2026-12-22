import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// Stores that lose or damage objects.
@Suite struct LossTests {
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
}
