import Foundation
import Testing
@testable import SyncKit

/// The Nextcloud store with a real server, which `SYNCKIT_NEXTCLOUD` names with
/// a person and their password: `http://anna:password@127.0.0.1:8080`. It makes a
/// folder of its own there, and deletes it at the end.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SYNCKIT_NEXTCLOUD"] != nil)) struct RealServiceTests {
    private let folderName = "SyncKit Test \(UUID().uuidString.prefix(8))"

    private func credentials() throws -> ServiceCredentials {
        var parts = try #require(URLComponents(string: ProcessInfo.processInfo.environment["SYNCKIT_NEXTCLOUD"] ?? ""))
        let user = try #require(parts.user), password = try #require(parts.password)
        (parts.user, parts.password) = (nil, nil)
        return ServiceCredentials(kind: .nextcloud, accountID: user, accountName: user, server: parts.string, login: user, user: user, password: password)
    }

    private func store() throws -> ServiceObjectStore {
        let secrets = MemorySecrets(), credentials = try credentials()
        try secrets.write("service", Wire.encode(credentials))
        var services = SyncServices(folder: try temporaryFolder(), secrets: secrets, deviceName: "SyncKit")
        services.interval = 0
        return services.store(.nextcloud, key: "service", account: credentials.accountID, folderName: folderName)
    }

    private func removeFolder() async throws {
        let credentials = try credentials(), password = Data("\(credentials.login ?? ""):\(credentials.password ?? "")".utf8).base64EncodedString()
        let url = try WebForm.url("\(credentials.server ?? "")/remote.php/dav/files/\(credentials.user ?? "")/\(WebForm.escape(folderName))")
        _ = try await SystemWeb().send(WebRequest(method: "DELETE", url: url, headers: ["Authorization": "Basic " + password]))
    }

    @Test func nextcloudKeepsObjects() async throws {
        let one = try store(), two = try store()
        #expect(try await one.list("").isEmpty)
        let long = "blob/" + String(repeating: "a", count: 235) + "/1"
        for name in ["log/a/1", "log/a/2", "blob/a/b/1", long] { try await one.create(name, Data(name.utf8)) }
        #expect(Set(try await two.list("")) == ["log/a/1", "log/a/2", "blob/a/b/1", long])
        #expect(try await two.get(long) == Data(long.utf8))
        await #expect(throws: ObjectStoreError.alreadyExists("log/a/1")) { try await two.create("log/a/1", Data([1])) }
        // The server says it too, not only the list.
        try await two.create("log/a/3", Data([3]))
        await #expect(throws: ObjectStoreError.alreadyExists("log/a/3")) { try await one.create("log/a/3", Data([1])) }
        try await two.delete("log/a/1")
        try await two.delete(long)
        try await two.delete(long)
        #expect(Set(try await one.list("")) == ["log/a/2", "log/a/3", "blob/a/b/1"])
        await #expect(throws: ObjectStoreError.notFound("log/a/1")) { try await one.get("log/a/1") }
        _ = try await one.roomLeft()
        try await removeFolder()
        await #expect(throws: CloudDataCleared.self) { try await one.list("") }
        await #expect(throws: CloudDataCleared.self) { try await one.create("blob/c/d/1", Data([1])) }
    }

    @Test func devicesSyncThroughNextcloud() async throws {
        let vault = TestVault(), mac = try TestDevice("Mac", store(), vault.clock), phone = try TestDevice("iPhone", store(), vault.clock)
        try await mac.set("note:1", "title", "From Mac")
        let photo = try await mac.engine.attach(content(9_000_000, seed: 1), to: entityID("note:1"), as: "photo")
        try await mac.engine.start(savedCode: vault.code)
        _ = try await mac.engine.uploadBlobs()
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        #expect(try await phone.value("note:1", "title") == "From Mac")
        #expect(try await phone.blob(photo) == content(9_000_000, seed: 1))
        try await removeFolder()
    }
}
