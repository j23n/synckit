import Foundation
import Testing
@testable import SyncKit

/// One of the services in memory, for the tests that hold for all of them.
struct AnyService: Sendable, CustomTestStringConvertible {
    let kind: ServiceKind
    var canTellChanges = true
    var testDescription: String { kind.name + (canTellChanges ? "" : " without changes") }

    static let all = ServiceKind.allCases.map { AnyService(kind: $0) } + [AnyService(kind: .oneDrive, canTellChanges: false)]

    func make() -> FakeService {
        switch kind {
        case .googleDrive: return FakeGoogle()
        case .oneDrive:
            let service = FakeMicrosoft()
            service.canTellChanges = canTellChanges
            return service
        case .nextcloud: return FakeNextcloud()
        }
    }
}

extension FakeService {
    func credentials(_ person: String = "anna") -> ServiceCredentials {
        switch self {
        case let google as FakeGoogle: google.signedIn(.googleDrive, person)
        case let microsoft as FakeMicrosoft: microsoft.signedIn(.oneDrive, person)
        default: (self as? FakeNextcloud ?? FakeNextcloud()).signedIn(person)
        }
    }

    func services(_ folder: URL, _ secrets: any SecretStore, clock: @escaping @Sendable () -> Date = { Date() }) -> SyncServices {
        var services = SyncServices(googleClientID: "123-abc.apps.googleusercontent.com", microsoftClientID: "id", microsoftRedirect: "msauth.org.example.app://auth", hasNextcloud: true,
                                    folder: folder, secrets: secrets, deviceName: "Notes (Mac)", transport: self, clock: clock)
        (services.interval, services.signInInterval) = (0, .milliseconds(10))
        return services
    }

    func store(_ folder: URL? = nil, _ secrets: MemorySecrets = MemorySecrets(), clock: @escaping @Sendable () -> Date = { Date() }) throws -> ServiceObjectStore {
        let credentials = credentials()
        try secrets.write("service", Wire.encode(credentials))
        return services(try folder ?? temporaryFolder(), secrets, clock: clock).store(credentials.kind, key: "service", account: credentials.accountID, folderName: "Notes Sync")
    }

    /// The person deletes the app's folder.
    func removeFolder() {
        switch self {
        case let google as FakeGoogle: google.folders.forEach { google.trash($0.id) }
        case let microsoft as FakeMicrosoft: microsoft.remove("Notes Sync")
        default: (self as? FakeNextcloud)?.remove("Notes Sync")
        }
    }
}

@Suite struct ServiceTests {
    /// For lists of blobs that are only made again after a while.
    private let clock = TestClock()

    @Test(arguments: AnyService.all) func objectsComeAndGo(_ any: AnyService) async throws {
        let service = any.make(), one = try service.store(), two = try service.store()
        #expect(try await one.list("").isEmpty)
        // Looking makes no folder.
        #expect(service.requests.allSatisfy { ["GET", "PROPFIND"].contains($0.method) })
        for number in 0..<11 { try await one.create("log/a/\(number)", Data([UInt8(number)])) }
        try await one.create("blob/a/b/1", Data([9]))
        #expect(try await two.list("log/").count == 11)
        #expect(try await two.list("blob/") == ["blob/a/b/1"])
        #expect(try await two.get("log/a/3") == Data([3]))
        #expect(try await two.get("blob/a/b/1") == Data([9]))
        await #expect(throws: ObjectStoreError.alreadyExists("log/a/3")) { try await two.create("log/a/3", Data([1])) }
        try await two.delete("log/a/3")
        try await two.delete("log/a/3")
        #expect(try await one.list("log/a/").count == 10)
        await #expect(throws: ObjectStoreError.notFound("log/a/3")) { try await one.get("log/a/3") }
        #expect(try await one.list("seen/").isEmpty)
        #expect(try await one.isStored("log/a/4"))
    }

    /// Such as an answer to a pairing code, a moment after it was written.
    @Test(arguments: AnyService.all) func readsWhatItHasNotListed(_ any: AnyService) async throws {
        let service = any.make(), one = try service.store(), two = try service.store()
        try await one.create("log/a/1", Data([1]))
        _ = try await two.list("")
        try await one.create("pair/b/2", Data([2]))
        #expect(try await two.get("pair/b/2") == Data([2]))
        try await two.delete("pair/b/2")
        #expect(try await one.list("pair/").isEmpty)
    }

    /// The file says nothing, and a start only asks for what changed.
    @Test(arguments: AnyService.all) func theListIsKeptEncrypted(_ any: AnyService) async throws {
        let service = any.make(), folder = try temporaryFolder(), secrets = MemorySecrets()
        let first = try service.store(folder, secrets)
        for number in 0..<11 { try await first.create("log/abcdef/\(number)", Data([1])) }
        _ = try await service.store(folder, secrets).list("")
        let file = try Data(contentsOf: folder.appendingPathComponent("service-listing"))
        #expect(file.range(of: Data("abcdef".utf8)) == nil && file.range(of: Data("anna".utf8)) == nil)
        service.forgetRequests()
        #expect(try await service.store(folder, secrets).list("log/").count == 11)
        if any.canTellChanges { #expect(service.requests.count <= 3) }
        try secrets.remove("service-listing-key")
        #expect(try await service.store(folder, secrets).list("log/").count == 11)
    }

    /// Nothing goes up until the person was asked.
    @Test(arguments: AnyService.all) func saysThatTheFolderIsGone(_ any: AnyService) async throws {
        let service = any.make(), one = try service.store(), two = try service.store()
        try await one.create("log/a/1", Data([1]))
        try await one.create("blob/a/b/1", Data([1]))
        #expect(try await two.list("").count == 2)
        #expect(try await one.list("").count == 2)
        service.removeFolder()
        await #expect(throws: CloudDataCleared.self) { try await one.list("") }
        await #expect(throws: CloudDataCleared.self) { try await one.list("") }
        await one.startAgain()
        #expect(try await one.list("").isEmpty)
        try await one.create("log/a/2", Data([2]))
        // The other device goes on in the new one.
        #expect(try await two.list("") == ["log/a/2"])
        #expect(try await two.get("log/a/2") == Data([2]))
    }

    @Test(arguments: AnyService.all) func aWriteIntoAFolderThatIsGoneFails(_ any: AnyService) async throws {
        let service = any.make(), one = try service.store()
        try await one.create("log/a/1", Data([1]))
        _ = try await one.list("")
        service.removeFolder()
        // OneDrive makes the folders that a file needs, and Google takes files
        // into a folder in the trash. The next look finds out.
        try? await one.create("log/a/2", Data([2]))
        if any.kind == .nextcloud { await #expect(throws: CloudDataCleared.self) { try await one.create("log/a/2", Data([2])) } }
    }

    @Test(arguments: AnyService.all) func saysWhenItIsFull(_ any: AnyService) async throws {
        let service = any.make(), store = try service.store()
        try await store.create("log/a/1", Data([1]))
        service.room = 3
        #expect(try await store.roomLeft() == 3)
        await #expect(throws: ObjectStoreError.unavailable(ServiceObjectStore.storageFull)) { try await store.create("log/a/2", Data(count: 10)) }
        service.room = nil
        try await store.create("log/a/2", Data(count: 10))
    }

    @Test(arguments: AnyService.all) func saysWhenTheSignInEnded(_ any: AnyService) async throws {
        let service = any.make(), store = try service.store()
        try await store.create("log/a/1", Data([1]))
        service.endAccess()
        (service as? FakeOAuthService)?.endSignIn()
        await #expect(throws: ObjectStoreError.unavailable(ServiceObjectStore.signedOut)) { try await store.list("") }
        await #expect(throws: ObjectStoreError.unavailable(ServiceObjectStore.signedOut)) { try await store.create("log/a/2", Data([1])) }
    }

    @Test(arguments: AnyService.all) func triesAgainWhenTheServiceIsBusy(_ any: AnyService) async throws {
        let service = any.make(), store = try service.store()
        try await store.create("log/a/1", Data([1]))
        service.once { _ in WebResponse(status: 429, headers: ["retry-after": "0"]) }
        service.once { _ in WebResponse(status: 503, headers: ["retry-after": "0"]) }
        #expect(try await store.list("") == ["log/a/1"])
        // Not for as long as this.
        service.once { _ in WebResponse(status: 503, headers: ["retry-after": "3600"]) }
        await #expect(throws: ObjectStoreError.unavailable("\(any.kind.name) is busy")) { try await store.list("") }
        service.once { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: ObjectStoreError.unavailable(ServiceObjectStore.unreachable)) { try await store.list("") }
        #expect(try await store.list("") == ["log/a/1"])
    }

    @Test(arguments: AnyService.all) func ignoresWhatIsNotAnObject(_ any: AnyService) async throws {
        let service = any.make(), store = try service.store()
        try await store.create("log/a/1", Data([1]))
        switch service {
        case let google as FakeGoogle: google.put("Holiday (1).jpg", in: google.folders[0].id); google.put("log.a.2", in: "elsewhere")
        default: break
        }
        #expect(try await store.list("") == ["log/a/1"])
    }

    /// Many at once, as when files go up while the app syncs.
    @Test(arguments: AnyService.all) func worksWithManyAtOnce(_ any: AnyService) async throws {
        let service = any.make(), store = try service.store(), other = try service.store(clock: { clock.now })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<30 {
                group.addTask { try await store.create((number % 2 == 0 ? "blob/" : "log/") + "a/\(number)", Data([UInt8(number)])) }
                if number % 5 == 0 { group.addTask { _ = try await store.list("") } }
            }
            try await group.waitForAll()
        }
        if let google = service as? FakeGoogle { #expect(google.folders.count == 1) }
        #expect(try await store.list("").count == 30)
        #expect(try await other.list("").count == 30)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<30 { group.addTask { try await store.delete((number % 2 == 0 ? "blob/" : "log/") + "a/\(number)") } }
            try await group.waitForAll()
        }
        clock.advance(days: 1)
        #expect(try await store.list("").isEmpty)
        #expect(try await other.list("").isEmpty)
    }

    /// Two devices sync, with files.
    @Test(arguments: AnyService.all) func devicesSyncThroughIt(_ any: AnyService) async throws {
        let service = any.make(), vault = TestVault(), clock = vault.clock
        let mac = try TestDevice("Mac", service.store(clock: { clock.now }), clock), phone = try TestDevice("iPhone", service.store(clock: { clock.now }), clock)
        try await mac.set("note:1", "title", "From Mac")
        let photo = try await mac.engine.attach(content(9_000_000, seed: 1), to: entityID("note:1"), as: "photo")
        try await mac.engine.start(savedCode: vault.code)
        _ = try await mac.engine.uploadBlobs()
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        #expect(try await phone.value("note:1", "title") == "From Mac")
        // A list of blobs may be old for a while.
        clock.advance(days: 1)
        _ = try await phone.sync()
        #expect(try await phone.blob(photo) == content(9_000_000, seed: 1))
        try await phone.set("note:1", "title", "From iPhone")
        _ = try await phone.sync()
        _ = try await mac.sync()
        #expect(try await mac.value("note:1", "title") == "From iPhone")
    }
}

/// What only one of them does.
@Suite struct ServiceDetailTests {
    @Test func tokensAreRenewedOnceForAll() async throws {
        let google = FakeGoogle(), secrets = MemorySecrets(), store = try google.store(nil, secrets)
        google.rotates = true
        try await store.create("log/a/1", Data([1]))
        google.endAccess()
        google.forgetRequests()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await store.get("log/a/1") } }
            try await group.waitForAll()
        }
        #expect(google.requests.filter { FakeService.path($0) == "/token" }.count == 1)
        // The new refresh token was kept.
        let saved = try Wire.decode(ServiceCredentials.self, from: #require(try secrets.read("service")))
        #expect(google.refreshTokens[saved.refreshToken ?? ""] == "anna")
    }

    @Test func aTokenThatEndsSoonIsRenewedFirst() async throws {
        let microsoft = FakeMicrosoft(), secrets = MemorySecrets(), clock = TestClock(), folder = try temporaryFolder()
        var credentials = microsoft.signedIn(.oneDrive)
        credentials.expiresAt = clock.now.addingTimeInterval(30)
        try secrets.write("service", Wire.encode(credentials))
        let store = microsoft.services(folder, secrets) { clock.now }.store(.oneDrive, key: "service", account: "anna", folderName: "Notes Sync")
        #expect(try await store.list("").isEmpty)
        #expect(microsoft.requests.first?.url.host == "login.microsoftonline.com")
    }

    @Test func aLockedKeychainIsNotTheEndOfASignIn() async throws {
        struct Locked: Error {}
        struct LockedSecrets: SecretStore {
            func read(_ name: String) throws -> Data? { throw Locked() }
            func write(_ name: String, _ data: Data) throws { throw Locked() }
            func remove(_ name: String) throws {}
        }
        let store = FakeGoogle().services(try temporaryFolder(), LockedSecrets()).store(.googleDrive, key: "service", account: "anna", folderName: "Notes Sync")
        await #expect(throws: Locked.self) { try await store.list("") }
    }

    @Test func twoFoldersOfTheAppBothCount() async throws {
        let google = FakeGoogle(), one = try google.store()
        try await one.create("log/a/1", Data([1]))
        _ = try await one.list("")
        let other = google.putFolder("Notes Sync")
        google.put("log.b.1", in: other)
        _ = google.putFolder("Another App Sync")
        #expect(Set(try await one.list("")) == ["log/a/1", "log/b/1"])
        #expect(try await one.get("log/b/1") == Data([1]))
        google.trash(other)
        #expect(try await one.list("") == ["log/a/1"])
    }

    /// Google's search may lag behind.
    @Test func aFolderThatTheSearchMissesIsNotGone() async throws {
        let google = FakeGoogle(), store = try google.store()
        google.isSearchLate = true
        try await store.create("log/a/1", Data([1]))
        _ = try await store.list("")
        #expect(google.folders.count == 1)
        google.isSearchLate = false
        #expect(try await store.get("log/a/1") == Data([1]))
    }

    @Test func aFolderBackFromTheTrashGoesOn() async throws {
        let google = FakeGoogle(), store = try google.store()
        try await store.create("log/a/1", Data([1]))
        _ = try await store.list("")
        google.trash(google.folders[0].id)
        await #expect(throws: CloudDataCleared.self) { try await store.list("") }
        google.files.values.filter(\.isFolder).forEach { google.trash($0.id, false) }
        #expect(try await store.list("") == ["log/a/1"])
    }

    @Test func duplicatesOfAnObjectAreOne() async throws {
        let google = FakeGoogle(), store = try google.store()
        try await store.create("log/a/1", Data([1]))
        google.put("log.a.1", in: google.folders[0].id)
        #expect(try await store.list("") == ["log/a/1"])
        try await store.delete("log/a/1")
        #expect(try await store.list("").isEmpty)
        #expect(google.files.values.filter { !$0.isFolder }.isEmpty)
    }

    @Test func oldTokensStartTheListAgain() async throws {
        let google = FakeGoogle(), microsoft = FakeMicrosoft()
        let one = try google.store(), two = try microsoft.store()
        for store in [one, two] {
            for number in 0..<9 { try await store.create("log/a/\(number)", Data([1])) }
            #expect(try await store.list("").count == 9)
        }
        google.forgetChanges()
        microsoft.forgetChanges()
        #expect(try await one.list("").count == 9)
        #expect(try await two.list("").count == 9)
    }

    @Test func aTokenOnlyGoesToMicrosoft() async throws {
        let microsoft = FakeMicrosoft(), store = try microsoft.store()
        try await store.create("log/a/1", Data([1]))
        #expect(try await store.get("log/a/1") == Data([1]))
        microsoft.once { request in
            request.url.path.hasSuffix("delta") || request.url.path.hasSuffix("changes") ? FakeService.json(["value": [], "@odata.nextLink": "https://example.org/steal"]) : nil
        }
        await #expect(throws: ObjectStoreError.self) { try await store.list("") }
        #expect(microsoft.requests.allSatisfy { $0.url.host != "example.org" })
    }

    @Test func nextcloudOnlyLooksIntoFoldersThatChanged() async throws {
        let cloud = FakeNextcloud(), one = try cloud.store(), two = try cloud.store()
        for number in 0..<40 { try await one.create("blob/a/\(number)", Data([1])) }
        try await one.create("log/a/1", Data([1]))
        #expect(try await two.list("").count == 41)
        cloud.forgetRequests()
        #expect(try await two.list("").count == 41)
        #expect(cloud.requests.count == 1)
        try await one.create("log/a/2", Data([1]))
        cloud.forgetRequests()
        #expect(try await two.list("").count == 42)
        #expect(cloud.requests.count == 2)
        #expect(cloud.paths.filter { $0.hasPrefix("Notes Sync/blobs/") }.count == 40)
    }

    /// The services take at most 250 characters.
    @Test func namesFitTheServices() async throws {
        let place = TestVault(), mac = try await place.first()
        _ = try await mac.engine.attach(content(10_000, seed: 1), to: entityID("note:hello"), as: "photo")
        _ = try await mac.sync()
        _ = try await mac.engine.uploadBlobs()
        #expect(place.store.all.keys.map(\.count).max() ?? 0 < 250)
        #expect(place.store.all.keys.contains { $0.hasPrefix("blob/") })
        for name in place.store.all.keys { #expect(ServiceFileName.object(ServiceFileName.file(name)) == name) }
    }
}
