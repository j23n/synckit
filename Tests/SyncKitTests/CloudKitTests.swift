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
        try lock.withLock {
            try open()
            guard records[name] == nil else { throw CloudError.exists }
            records[name] = data
            history.append(name)
        }
    }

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
