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

    @Test func theRoomNeededIsWhatTheAppSaysOrWhatTheLibraryTakes() async throws {
        let mac = try place.device("Mac", kind: "mac")
        await mac.model.refresh()
        await mac.model.measureStorage()
        #expect(mac.model.roomNeeded == nil)
        try await mac.service.add("Photo")
        mac.service.storage = [SyncStoragePart("Photos", bytes: 2_000_000_000)]
        await mac.model.refresh()
        await mac.model.measureStorage()
        #expect(mac.model.roomNeeded == mac.model.storage?.total && mac.model.asksAboutRoom)
        mac.service.bytes = 999_999_999
        await mac.model.refresh()
        #expect(mac.model.roomNeeded == 999_999_999 && !mac.model.asksAboutRoom)
        mac.service.bytes = 1_000_000_000
        await mac.model.refresh()
        #expect(mac.model.asksAboutRoom)
    }

    @Test func aFullStorageIsSaidAboveTheLibraryToo() async throws {
        let mac = try await place.first()
        #expect(mac.model.fullCard == nil)
        try await mac.service.engine.attach(Data(repeating: 7, count: 400), to: try await mac.service.add("Photo"), as: "file")
        mac.store.fail(ObjectStoreError.unavailable(CloudKitObjectStore.storageFull))
        await mac.model.sync()
        #expect(mac.model.fullCard?.title == "Your iCloud storage is full")
        #expect(mac.model.headline == SyncHeadline(mac.model.status, isSyncing: false, isPaused: true, now: place.clock.now, text: mac.model.text))
        #expect(mac.model.headline?.title == "1 file left to upload" && mac.model.headline?.detail == "Uploads go on once there’s room.")
        #expect(mac.model.summary.title == "Your iCloud storage is full" && mac.model.summary.detail == "1 file left to upload")
        mac.model.hideFullCard()
        #expect(mac.model.fullCard == nil && mac.cards == ["full"])
        place.clock.advance(days: 8)
        #expect(mac.model.fullCard != nil)
        mac.store.fail(nil)
        await mac.model.sync()
        try await until { mac.model.status.transfers.uploadsLeft == 0 }
        #expect(mac.model.fullCard == nil && mac.model.headline?.kind == .good)
    }

    /// Only the files are refused: small changes may still fit.
    @Test func filesThatDontFitAreSaidInTheFirstLine() {
        var status = SyncStatus()
        (status.phase, status.lastSynced, status.transferTrouble, status.transfers) = (.on, place.clock.now, .storageFull, SyncTransfers(uploadsLeft: 126))
        let headline = SyncHeadline(status, isSyncing: false, isPaused: false, now: place.clock.now, text: SyncText(app: notes, device: "Mac"))
        #expect(headline.kind == .waits && headline.title == "126 files left to upload" && headline.detail == "Uploads go on once there’s room.")
    }

    @Test func theSummarySaysTheSameAsThePage() async throws {
        let mac = try place.device("Mac", kind: "mac")
        await mac.model.refresh()
        #expect(mac.model.summary.kind == .off && mac.model.summary.title == "Sync is off" && mac.model.summary.detail == nil)
        try await mac.service.add("Photo")
        await mac.model.refresh()
        #expect(mac.model.summary.detail == "Only on this Mac")
        mac.model.libraryPlace = "Your library is in iCloud Drive."
        #expect(mac.model.summary.detail == nil)

        let other = try await TestPlace().first()
        #expect(other.model.summary.kind == .good && other.model.summary.title == "Up to date" && other.model.summary.detail == other.model.headline?.detail)
        other.model.appQuestions = 2
        #expect(other.model.summary.kind == .needsPerson && other.model.summary.title == "Sync needs you" && other.model.summary.detail == "2 questions")
        // The page says it too.
        #expect(other.model.headline?.kind == .waits && other.model.headline?.asksPerson == true && other.model.headline?.title == "2 questions for you" && other.model.headline?.detail == "Synced just now")
        other.store.fail(ObjectStoreError.unavailable(CloudKitObjectStore.storageFull))
        try await other.service.add("Another")
        await other.model.sync()
        #expect(other.model.summary.title == "Your iCloud storage is full")
    }
}
