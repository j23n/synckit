import Foundation
import Testing
@testable import SyncKit

/// iCloud's private database in memory: records in one zone, and a history of
/// their changes that is handed out in pages.
final class MemoryCloud: CloudDatabase, @unchecked Sendable {
    private let lock = NSLock()
    private var user = "ada"
    private var records: [String: Data] = [:]
    private var history: [String] = []
    private var hasZone = false, isCleared = false, oldestToken = 0
    /// Tokens handed out since the older ones expired.
    private var issued: Set<Int> = []
    private(set) var pages = 0
    /// How many objects each request had.
    private(set) var saves: [Int] = []
    /// What the next requests answer, for the whole or for the first object.
    private var troubles: [(error: CloudError, isForAll: Bool)] = []
    /// Runs once, after the next page was made and before it's handed out.
    var beforePage: (@Sendable () async throws -> Void)?
    let pageSize: Int

    init(pageSize: Int = 5) { self.pageSize = pageSize }

    private func open() throws {
        if isCleared { throw CloudError.cleared }
        if !hasZone { throw CloudError.noZone }
    }

    func account() async throws -> String { lock.withLock { user } }

    func changes(after token: Data?) async throws -> CloudChanges {
        let page = try lock.withLock {
            try open()
            pages += 1
            let start = token.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
            if token != nil, start < oldestToken, !issued.contains(start) { throw CloudError.tokenExpired }
            let end = min(start + pageSize, history.count)
            issued.insert(end)
            let names = Set(history[start..<end])
            return CloudChanges(saved: names.filter { records[$0] != nil }, deleted: names.filter { records[$0] == nil }, token: Data(String(end).utf8), hasMore: end < history.count)
        }
        if let action = lock.withLock({ defer { beforePage = nil }; return beforePage }) { try await action() }
        return page
    }

    func save(_ name: String, _ data: Data) async throws {
        for case let error? in try await save([NewObject(name, data)]) { throw error }
    }

    func save(_ objects: [NewObject]) async throws -> [(any Error)?] {
        try lock.withLock {
            try open()
            saves.append(objects.count)
            var first: CloudError?
            if let trouble = troubles.popLast() {
                if trouble.isForAll { throw trouble.error }
                first = trouble.error
            }
            let inline = objects.map(\.data.count).filter { $0 <= CloudKitObjectStore.inlineLimit }.reduce(0, +)
            guard objects.count <= 200, inline <= 2_000_000 else { throw CloudError.tooLarge }
            return objects.enumerated().map { index, object in
                if index == 0, let first { return first }
                guard records[object.name] == nil else { return CloudError.exists }
                records[object.name] = object.data
                history.append(object.name)
                return nil
            }
        }
    }

    func trouble(_ error: CloudError, isForAll: Bool = true) { lock.withLock { troubles.insert((error, isForAll), at: 0) } }

    func fetch(_ name: String) async throws -> Data {
        try lock.withLock {
            try open()
            guard let data = records[name] else { throw CloudError.notFound }
            return data
        }
    }

    func delete(_ name: String) async throws {
        try lock.withLock {
            try open()
            guard records.removeValue(forKey: name) != nil else { throw CloudError.notFound }
            history.append(name)
        }
    }

    func makeZone() async throws { lock.withLock { (hasZone, isCleared) = (true, false) } }
    func subscribe() async throws {}

    var names: Set<String> { lock.withLock { Set(records.keys) } }
    var zoneExists: Bool { lock.withLock { hasZone } }
    func expireTokens() { lock.withLock { (oldestToken, issued) = (.max, []) } }
    /// `forgets` is a server that only says that there's no such zone.
    func clear(forgets: Bool = false) { lock.withLock { (records, history, hasZone, isCleared) = ([:], [], false, !forgets) } }
    func signIn(_ other: String) { lock.withLock { (user, records, history, hasZone, isCleared) = (other, [:], [], false, false) } }
}

@Suite struct CloudKitTests {
    let cloud = MemoryCloud(), secrets = MemorySecrets()

    private func store(_ folder: URL, _ secrets: MemorySecrets? = nil) -> CloudKitObjectStore {
        CloudKitObjectStore(database: cloud, folder: folder, secrets: secrets ?? self.secrets, interval: 0)
    }

    private func fill(_ store: CloudKitObjectStore, _ numbers: Range<Int>) async throws {
        for number in numbers { try await store.create("log/a/\(number)", Data([UInt8(number)])) }
    }

    @Test func objectsComeAndGo() async throws {
        let one = store(try temporaryFolder()), two = store(try temporaryFolder(), MemorySecrets())
        #expect(try await one.list("").isEmpty)
        #expect(!cloud.zoneExists)
        try await fill(one, 0..<12)
        #expect(try await two.list("log/").count == 12)
        #expect(try await two.get("log/a/3") == Data([3]))
        await #expect(throws: ObjectStoreError.alreadyExists("log/a/3")) { try await two.create("log/a/3", Data()) }
        try await two.delete("log/a/3")
        try await two.delete("log/a/3")
        #expect(try await one.list("log/a/").count == 11)
        await #expect(throws: ObjectStoreError.notFound("log/a/3")) { try await one.get("log/a/3") }
        #expect(try await one.list("seen/").isEmpty)
    }

    @Test func manyGoInAFewRequests() async throws {
        let store = store(try temporaryFolder())
        try await fill(store, 0..<2)
        let before = cloud.saves.count
        // The first is there already, and the last two need an asset each.
        let sizes = [1] + Array(repeating: 40_000, count: 60) + [300_000, 5_000_000]
        let objects = sizes.enumerated().map { NewObject("log/a/\($0.offset + 1)", Data(count: $0.element)) }
        let results = await store.create(objects)
        #expect(throws: ObjectStoreError.alreadyExists("log/a/1")) { try results[0].get() }
        for result in results.dropFirst() { try result.get() }
        #expect(cloud.saves.dropFirst(before).sorted() == [2, 23, 38])
        #expect(try await store.list("").count == 64)
        #expect(try await store.get("log/a/63").count == 5_000_000)
        #expect(await store.create([NewObject]()).isEmpty)
    }

    @Test func manyWaitWhileICloudIsBusy() async throws {
        let store = store(try temporaryFolder()), objects = (0..<8).map { NewObject("log/a/\($0)", Data([1])) }
        cloud.trouble(.busy(0.01))
        cloud.trouble(.tooLarge)
        cloud.trouble(.busy(0.01), isForAll: false)
        // The first request makes the zone.
        for result in await store.create(objects) { try result.get() }
        #expect(cloud.saves == [8, 8, 4, 1, 4])
        #expect(cloud.names.count == 8)
        // Not for hours.
        cloud.trouble(.busy(3600))
        let late = await store.create([NewObject("log/a/8", Data())])
        #expect(throws: ObjectStoreError.unavailable("iCloud is busy")) { try late[0].get() }
        #expect(cloud.names.count == 8)
    }

    /// Thumbnails would take days one by one: iCloud needs about a second for
    /// each request, however little is in it.
    @Test func smallFilesGoUpTogether() async throws {
        let mac = try TestDevice("Mac", store(try temporaryFolder()), TestClock())
        try await mac.engine.start(savedCode: RecoveryCode())
        var references: [BlobReference] = []
        for number in 0..<130 { references.append(try await mac.engine.attach(content(300 + number, seed: 1), to: entityID("photo:\(number)"), as: "thumb")) }
        // Three objects: the list of its chunks and two chunks.
        let large = try await mac.engine.attach(content(5_000_000, seed: 2), to: entityID("photo:0"), as: "original")
        try await mac.sync()
        let before = cloud.saves.count
        #expect(try await mac.engine.uploadBlobs() == 131)
        #expect(cloud.saves.dropFirst(before).sorted() == [1, 2, 30, 100])
        #expect(try await mac.engine.blobsToUpload().isEmpty)
        for reference in [references[0], references[129], large] {
            #expect(try await mac.engine.evict(reference))
            try await mac.engine.download(reference)
        }
        #expect(try await mac.engine.read(large) == content(5_000_000, seed: 2))
    }

    /// After a start, only what changed since is fetched. The file says
    /// nothing, and without its key everything is fetched again.
    @Test func theListIsKeptEncrypted() async throws {
        let folder = try temporaryFolder()
        try await fill(store(folder), 0..<12)
        #expect(try await store(folder).list("").count == 12)
        let data = try Data(contentsOf: folder.appendingPathComponent("cloud-listing"))
        #expect(data.range(of: Data("log/a".utf8)) == nil)
        var before = cloud.pages
        #expect(try await store(folder).list("").count == 12)
        #expect(cloud.pages - before == 1)
        before = cloud.pages
        #expect(try await store(folder, MemorySecrets()).list("").count == 12)
        #expect(cloud.pages - before == 3)
    }

    @Test func anExpiredTokenStartsTheListAgain() async throws {
        let store = store(try temporaryFolder()), other = self.store(try temporaryFolder())
        try await fill(store, 0..<12)
        #expect(try await store.list("").count == 12)
        for number in 0..<12 { try await other.delete("log/a/\(number)") }
        cloud.expireTokens()
        #expect(try await store.list("").isEmpty)
    }

    /// A page from before a write must not undo it in the list.
    @Test func aWriteDuringAFetchCounts() async throws {
        let store = store(try temporaryFolder())
        try await fill(store, 0..<3)
        cloud.beforePage = {
            try await store.delete("log/a/1")
            try await store.create("log/a/7", Data())
        }
        #expect(try await Set(store.list("")) == ["log/a/0", "log/a/2", "log/a/7"])
    }

    /// A library doesn't move to whoever signs in next without being asked.
    @Test func anotherAccountGetsNothingUntilAsked() async throws {
        let folder = try temporaryFolder(), store = store(folder)
        try await fill(store, 0..<3)
        #expect(try await store.list("").count == 3)
        cloud.signIn("grace")
        await #expect(throws: CloudAccountChanged.self) { try await store.list("") }
        await #expect(throws: CloudAccountChanged.self) { try await self.store(folder).list("") }
        await #expect(throws: CloudAccountChanged.self) { try await self.fill(store, 3..<4) }
        // Nor when they use the app too.
        try await cloud.makeZone()
        try await cloud.save("log/b/0", Data())
        await #expect(throws: CloudAccountChanged.self) { try await self.fill(store, 3..<4) }
        await #expect(throws: CloudAccountChanged.self) { try await self.fill(self.store(folder), 3..<4) }
        await #expect(throws: CloudAccountChanged.self) { try await store.get("log/a/0") }
        await #expect(throws: CloudAccountChanged.self) { try await store.delete("log/b/0") }
        #expect(cloud.names == ["log/b/0"])
        try await store.startAgain()
        #expect(try await store.list("") == ["log/b/0"])
        try await fill(store, 0..<1)
        #expect(try await Set(self.store(folder).list("")) == ["log/a/0", "log/b/0"])
    }

    /// Someone who deletes the app's data in iCloud doesn't want it back
    /// without being asked.
    @Test(arguments: [false, true]) func clearedDataStaysAwayUntilAsked(forgets: Bool) async throws {
        let store = store(try temporaryFolder())
        let mac = try TestDevice("Mac", store, TestClock())
        try await mac.engine.start(savedCode: RecoveryCode())
        try await mac.set("person:ada", "name", "Ada")
        try await mac.sync()
        cloud.clear(forgets: forgets)
        for _ in 0..<2 {
            await #expect(throws: CloudDataCleared.self) { try await mac.sync() }
            await #expect(throws: CloudDataCleared.self) { try await store.create("log/a/1", Data()) }
        }
        #expect(!cloud.zoneExists && cloud.names.isEmpty)
        try await store.startAgain()
        try await mac.sync()
        #expect(cloud.zoneExists)
        #expect(try await mac.value("person:ada", "name") == "Ada")
    }

    @Test func devicesSyncThroughIt() async throws {
        let clock = TestClock(), macs = MemorySecrets(), phones = MemorySecrets()
        let mac = try TestDevice("Mac", store(try temporaryFolder(), macs), clock), phone = try TestDevice("iPhone", store(try temporaryFolder(), phones), clock)
        let code = RecoveryCode()
        try await mac.engine.start(savedCode: code)
        try await mac.set("person:ada", "name", "Ada")
        let photo = mac.folder.appendingPathComponent("photo"), content = content(5_000_000, seed: 3)
        try content.write(to: photo)
        let reference = try await mac.engine.attach(photo, to: entityID("person:ada"), as: "avatar")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await phone.engine.recover(with: code, keeping: [await mac.id], keepingEdits: false)
        try await phone.sync()
        #expect(try await phone.value("person:ada", "name") == "Ada")
        try await phone.engine.download(reference)
        #expect(try await phone.engine.read(reference) == content)
    }
}
