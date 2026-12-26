import Foundation
import Testing
@testable import SyncKit

/// A folder whose files go up when the test says so.
private final class SlowFolder: FolderAccess, @unchecked Sendable {
    private let base = LocalFolderAccess(), lock = NSLock()
    private var up: Set<String> = [], dropped: [String] = [], tells = true

    func goUp(_ part: String) { lock.withLock { _ = up.insert(part) } }
    func stopTelling() { lock.withLock { tells = false } }
    var droppedNames: [String] { lock.withLock { dropped.sorted() } }

    private func isUp(_ url: URL) -> Bool? { lock.withLock { tells ? up.contains { url.path.contains($0) } : nil } }

    func listFiles(in folder: URL) async throws -> [String] { try base.listFiles(in: folder) }
    func fileExists(at url: URL) async -> Bool { base.fileExists(at: url) }
    func readData(at url: URL) async throws -> Data { try base.readData(at: url) }
    func createFile(at url: URL, with data: Data) async throws -> Bool { try base.createFile(at: url, with: data) }
    func removeFile(at url: URL, in folder: URL) async throws { try base.removeFile(at: url, in: folder) }
    func isUploaded(at url: URL) async throws -> Bool { isUp(url) ?? true }
    func isConfirmed(at url: URL) async throws -> Bool { isUp(url) ?? false }
    func dropCopy(of url: URL) async throws { lock.withLock { dropped.append(url.lastPathComponent) } }
}

/// Places: iCloud or a folder that the person picks.
struct PlaceTests {
    private let folder: URL
    private let defaults: UserDefaults
    private let cloud = MemoryStore()

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("PlaceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Music"), withIntermediateDirectories: true)
        defaults = try #require(UserDefaults(suiteName: "PlaceTests-\(UUID().uuidString)"))
    }

    private var music: URL { folder.appendingPathComponent("Music", isDirectory: true) }
    /// As the app makes it each time it starts.
    private func places() -> SyncPlaceStore { SyncPlaceStore(cloud: cloud, folderName: "Notes Sync", reach: LocalFolderReach(), defaults: defaults) }
    private let gone = ObjectStoreError.unavailable(SyncPlaceStore.folderGone)

    // MARK: What has gone up

    @Test func aFolderSaysWhatWaitsAndDropsWhatIsUp() async throws {
        let files = SlowFolder(), store = FolderObjectStore(folder: music, files: files)
        for name in ["log/a/1", "blob/a/x/1", "blob/a/y/1"] { try await store.create(name, Data("1".utf8)) }
        #expect(try await store.settle().sorted() == ["blob/a/x/1", "blob/a/y/1", "log/a/1"])
        #expect(files.droppedNames.isEmpty)
        files.goUp("/x/")
        files.goUp("log/")
        #expect(try await store.settle() == ["blob/a/y/1"])
        // A log is small, and read again when the vault is recovered.
        #expect(files.droppedNames == ["1"])
    }

    @Test func aFolderThatCantTellNeverLosesACopy() async throws {
        let files = SlowFolder(), store = FolderObjectStore(folder: music, files: files)
        files.stopTelling()
        try await store.create("blob/a/x/1", Data("1".utf8))
        #expect(try await store.isStored("blob/a/x/1"))
        #expect(try await !store.isConfirmed("blob/a/x/1"))
        #expect(try await store.settle().isEmpty)
        #expect(files.droppedNames.isEmpty)
    }

    /// The device could be the only one that has the file.
    @Test func aFileStaysWhereNobodyConfirmsThatItIsUp() async throws {
        let files = SlowFolder(), clock = TestClock()
        files.stopTelling()
        let engine = try SyncEngine(app: testApp, folder: folder.appendingPathComponent("engine"), store: FolderObjectStore(folder: music, files: files), secrets: MemorySecrets(),
                                    deviceName: "Mac", deviceKind: "mac", usesEnclave: false) { clock.now }
        try await engine.start(savedCode: RecoveryCode())
        let id = try #require(EntityID.random(kind: "note"))
        let blob = try await engine.attach(Data(repeating: 7, count: 400), to: id, as: "file")
        try await engine.sync()
        #expect(try await engine.uploadBlobs() == 1)
        #expect(try await !engine.evict(blob))
        #expect(engine.isOnDevice(blob))
    }

    // MARK: Which place

    @Test func aFolderIsOnTrialUntilItIsKept() async throws {
        let first = places()
        #expect(first.folder == nil && !first.isFolder)
        let tried = try first.tryFolder(music)
        #expect(tried.name == "Notes Sync" && tried.picked == "Music" && tried.location == "Music")
        // Looking writes nothing.
        #expect(try await first.list("").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tried.url.path))
        // The app stops here, and the step begins again.
        let second = places()
        #expect(second.isOnTrial && second.isFolder)
        second.undo()
        #expect(!second.isFolder && !places().isFolder)

        try second.tryFolder(music)
        try second.makeFolder()
        second.keep()
        try await second.create("log/a/1", Data("1".utf8))
        #expect(cloud.all.isEmpty)
        let third = places()
        #expect(!third.isOnTrial)
        #expect(try await third.list("") == ["log/a/1"])
        #expect(try await third.settle() == SyncUploads())
    }

    @Test func theAppsOwnFolderCountsToo() async throws {
        let first = places()
        try first.tryFolder(music)
        try first.makeFolder()
        first.keep()
        try await first.create("log/a/1", Data("1".utf8))
        let other = SyncPlaceStore(cloud: nil, folderName: "Notes Sync", reach: LocalFolderReach(), defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        #expect(!other.hasStore)
        let picked = try other.tryFolder(music.appendingPathComponent("Notes Sync"))
        #expect(picked.picked == "Music" && picked.name == "Notes Sync")
        #expect(other.hasStore)
        #expect(try await other.list("") == ["log/a/1"])
    }

    /// An empty list would look like a store that lost everything.
    @Test(arguments: ["Music", "Music/Notes Sync"])
    func aFolderThatIsGoneIsNeverEmpty(_ part: String) async throws {
        let store = places()
        try store.tryFolder(music)
        try store.makeFolder()
        store.keep()
        try await store.create("log/a/1", Data("1".utf8))
        let away = folder.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: folder.appendingPathComponent(part), to: away)
        for store in [store, places()] {
            await #expect(throws: gone) { try await store.list("") }
            await #expect(throws: gone) { try await store.create("log/a/2", Data()) }
            #expect(store.isFolder && store.folder == nil)
        }
        #expect(cloud.all.isEmpty)
        // It's back.
        try FileManager.default.moveItem(at: away, to: folder.appendingPathComponent(part))
        #expect(try await store.list("") == ["log/a/1"])
    }

    @Test func onlyTheRightFolderTakesThePlaceOfOneThatIsGone() async throws {
        let store = places(), moved = folder.appendingPathComponent("Moved"), wrong = folder.appendingPathComponent("Wrong")
        try store.tryFolder(music)
        try store.makeFolder()
        store.keep()
        try await store.create("log/a/1", Data("1".utf8))
        try FileManager.default.createDirectory(at: wrong, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: music, to: moved)
        let isRight: @Sendable (any ObjectStore) async throws -> Bool = { try await $0.list("") == ["log/a/1"] }
        #expect(try await !store.replaceFolder(with: wrong, if: isRight))
        await #expect(throws: gone) { try await store.list("") }
        #expect(try await store.replaceFolder(with: moved, if: isRight))
        #expect(try await places().list("") == ["log/a/1"])
        #expect(store.folder?.picked == "Moved")
    }

    /// Going on in iCloud would put a second copy of the vault there.
    @Test func aPlaceFromANewerVersionIsNotTakenForICloud() async throws {
        defaults.set(Data(#"{"place":{"kind":"drive"}}"#.utf8), forKey: "SyncKit.place")
        let store = places()
        await #expect(throws: ObjectStoreError.self) { try await store.list("") }
        await #expect(throws: ObjectStoreError.self) { try await store.create("log/a/1", Data()) }
        #expect(cloud.all.isEmpty)
    }

    // MARK: The code

    @Test func aScannedCodeNamesTheFolder() throws {
        let folder = PairingCode.Folder(name: "Musik: für 2", place: "iCloud Drive"), code = PairingCode(app: "a.b", folder: folder)
        let scanned = try #require(PairingCode(code.qrContent, app: "a.b"))
        #expect(scanned == code && scanned.folder == folder && scanned.isScanned)
        let typed = try #require(PairingCode(code.text, app: "a.b"))
        #expect(typed == code && typed.folder == nil && !typed.isScanned)
        // iCloud's codes are as they were.
        let plain = PairingCode(app: "a.b")
        #expect(plain.qrContent.split(separator: ":").count == 3)
        #expect(PairingCode(plain.qrContent, app: "a.b")?.folder == nil)
        // Another kind of place, from a newer version.
        #expect(PairingCode(plain.qrContent + ":drive:x", app: "a.b") == nil)
    }
}
