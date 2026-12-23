import Foundation
import Testing
@testable import SyncKit

/// Copies that an app made while the format still changed (``EarlierCopy``).
@Suite struct EarlierCopyTests {
    /// What such a copy remembered, as far as it matters here.
    private struct EarlierState: Encodable {
        var device: String
        var vault: String?
        var hasOfferedID = false
        var returned: Set<String> = []
        var applied: [String: Int] = [:]
    }

    /// Turns the device's folder into one from before.
    private func age(_ device: TestDevice, vault: String? = nil, _ references: [BlobReference]) async throws {
        await device.engine.close()
        for reference in references {
            let blobs = device.folder.appendingPathComponent("blobs")
            try FileManager.default.moveItem(at: blobs.appendingPathComponent(reference.fileName), to: blobs.appendingPathComponent(reference.keyName))
        }
        let database = try Database(url: device.folder.appendingPathComponent("sync.sqlite")) { try LocalKey.load(from: device.secrets, isNew: $0).database }
        try database.run("UPDATE meta SET value = ? WHERE key = 'state'", .blob(Wire.encode(EarlierState(device: "0f0e0d0c-0000-4000-8000-000000000001", vault: vault))))
        database.close()
        for name in device.secrets.deviceKeys { try device.secrets.remove(name) }
    }

    @Test func aCopyWithoutAVaultGoesOn() async throws {
        let vault = TestVault(), mac = try vault.device("Mac")
        try await mac.set("person:ada", "name", "Ada")
        let reference = try await mac.engine.attach(mac.file(5_000_000), to: entityID("person:ada"), as: "avatar")
        try await age(mac, [reference])
        for _ in 0..<2 {
            try await mac.restart()
            #expect(await mac.engine.phase == .off)
            #expect(try await mac.value("person:ada", "name") == "Ada")
            #expect(try await mac.engine.read(reference) == content(5_000_000, seed: 1))
        }

        try await mac.engine.start(savedCode: vault.code)
        try await mac.engine.uploadBlobs()
        let phone = try vault.device("iPhone")
        try await vault.pair(phone, via: mac)
        try await phone.sync()
        #expect(try await phone.value("person:ada", "name") == "Ada")
        try await phone.engine.download(reference)
        #expect(try await phone.engine.read(reference) == content(5_000_000, seed: 1))
    }

    /// The app then offers to delete it.
    @Test func aCopyInAVaultDoesntOpen() async throws {
        let mac = try await TestVault().first()
        try await age(mac, vault: "0f0e0d0c-0000-4000-8000-000000000002", [])
        await #expect(throws: SyncError.unreadableCopy) { try await mac.restart() }
    }
}
