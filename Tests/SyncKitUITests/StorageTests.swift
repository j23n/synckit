import Foundation
import SyncKit
import Testing
@testable import SyncKitUI

@MainActor
struct StorageTests {
    let place = TestPlace()

    @Test func theSizeIsThereBeforeSyncIsOn() async throws {
        let mac = try place.device("Mac", kind: "mac")
        #expect(mac.model.storage == nil)
        let photo = try await mac.service.add("Photo")
        await mac.model.measureStorage()
        let before = try #require(mac.model.storage)
        #expect(before.parts.map(\.title) == ["Database"])
        #expect(before.total > 0 && before.details.isEmpty)

        try await mac.service.engine.attach(Data(repeating: 7, count: 500_000), to: photo, as: "file")
        await mac.model.measureStorage()
        let after = try #require(mac.model.storage)
        #expect(after.details.map(\.title) == ["Files", "Database"])
        #expect(after.parts[0].bytes >= 500_000 && after.parts[0].bytes < 501_000)
        #expect(after.total == after.parts[0].bytes + after.parts[1].bytes)
    }

    @Test func whatTheAppKeepsItselfCounts() async throws {
        let mac = try place.device("Mac", kind: "mac"), files = place.folder.appendingPathComponent("own/covers")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Data(count: 1000).write(to: files.appendingPathComponent("one"))
        let database = place.folder.appendingPathComponent("songs.db")
        try Data(count: 200).write(to: database)
        let missing = place.folder.appendingPathComponent("songs.db-wal")
        mac.service.storage = [SyncStoragePart("Songs", files: [database, missing, files.deletingLastPathComponent()]), SyncStoragePart("Previews", bytes: 0)]
        await mac.model.measureStorage()
        let storage = try #require(mac.model.storage)
        #expect(storage.details.map(\.title) == ["Songs", "Database"])
        #expect(storage.parts[0].bytes == 1200)
        #expect(await storage.total == 1200 + mac.service.engine.localSize().database)
    }

    @Test func aCopyBesideTheAppsOwnLibraryIsOneRow() {
        var app = notes
        app.keepsOwnLibrary = true
        let storage = SyncStorage(LocalSize(blobs: 30, database: 12), own: [SyncStoragePart("Notes", bytes: 100)], app: app)
        #expect(storage.details == [SyncStoragePart("Notes", bytes: 100), SyncStoragePart("Sync’s copy", bytes: 42)])
        #expect(storage.total == 142)
    }
}
