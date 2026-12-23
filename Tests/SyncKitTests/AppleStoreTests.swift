#if canImport(Darwin)
import Foundation
import Security
import Testing
@testable import SyncKit

/// Coordinated access to a store's folder, on the local file system, and the
/// Keychain. Only a Mac runs these.
struct AppleStoreTests {
    @Test func coordinatedStore_createsReadsListsAndDeletes() async throws {
        let anchor = try temporaryFolder(), folder = anchor.appendingPathComponent("Sync")
        defer { try? FileManager.default.removeItem(at: anchor) }
        let store = FolderObjectStore(folder: folder, files: CoordinatedFolderAccess(inside: anchor))
        // Nobody has made the store's folder yet.
        #expect(try await store.list("log/") == [])

        try await store.create("log/a/1", Data("one".utf8))
        try await store.create("log/b/1", Data("two".utf8))
        #expect(try await store.list("log/").sorted() == ["log/a/1", "log/b/1"])
        #expect(try await store.get("log/a/1") == Data("one".utf8))
        #expect(try await store.isStored("log/a/1"))
        await #expect(throws: ObjectStoreError.alreadyExists("log/a/1")) { try await store.create("log/a/1", Data()) }
        #expect(try await store.get("log/a/1") == Data("one".utf8))
        await #expect(throws: ObjectStoreError.notFound("log/c/1")) { try await store.get("log/c/1") }

        try await store.delete("log/a/1")
        try await store.delete("log/a/1")
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("log/a").path))
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(try await store.list("log/") == ["log/b/1"])
    }

    /// An unreachable folder must not look like an empty one.
    @Test func coordinatedStore_throwsWhenTheAnchorIsGone() async throws {
        let parent = try temporaryFolder(), anchor = parent.appendingPathComponent("gone")
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = FolderObjectStore(folder: anchor.appendingPathComponent("Sync"), files: CoordinatedFolderAccess(inside: anchor))
        await #expect(throws: ObjectStoreError.self) { try await store.list("log/") }
        await #expect(throws: ObjectStoreError.self) { try await store.list("") }
    }

    /// Someone else's coordinated access can go on for any time.
    @Test func coordinatedAccess_givesUpOnAFileInUse() async throws {
        let anchor = try temporaryFolder(), url = anchor.appendingPathComponent("1")
        defer { try? FileManager.default.removeItem(at: anchor) }
        let isHeld = DispatchSemaphore(value: 0), isDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: nil) { _ in
                isHeld.signal()
                isDone.wait()
            }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                isHeld.wait()
                continuation.resume()
            }
        }
        let access = CoordinatedFolderAccess(inside: anchor, lockPatience: 0.5)
        await #expect(throws: (any Error).self) { try await access.createFile(at: url, with: Data("one".utf8)) }
        isDone.signal()
        #expect(try await access.createFile(at: url, with: Data("one".utf8)))
    }

    @Test func realName_undoesPlaceholders() {
        #expect(CoordinatedFolderAccess.realName(of: ".1.icloud") == "1")
        #expect(CoordinatedFolderAccess.realName(of: "1") == "1")
        #expect(CoordinatedFolderAccess.realName(of: ".DS_Store") == ".DS_Store")
    }

    /// `swift test` isn't signed by a team, so on a Mac this is the login
    /// keychain.
    @Test func keychain_keepsChangesAndRemovesASecret() throws {
        let store = KeychainSecretStore(service: "com.j23n.synckit.tests.\(UUID().uuidString)", fallsBackToLoginKeychain: true)
        defer { try? store.remove("key") }
        #expect(try store.read("key") == nil)

        try store.write("key", Data("first".utf8))
        #expect(try store.read("key") == Data("first".utf8))
        #expect(try store.read("other") == nil)

        try store.write("key", Data("second".utf8))
        #expect(try store.read("key") == Data("second".utf8))

        try store.remove("key")
        #expect(try store.read("key") == nil)
        try store.remove("key")
    }

    #if os(macOS)
    /// Without the fallback, a build that may not use the Keychain says so. A
    /// secret that it can't look for must never count as missing.
    @Test func keychain_throwsWhereItMayNotBeUsed() {
        let store = KeychainSecretStore(service: "com.j23n.synckit.tests.\(UUID().uuidString)")
        #expect(throws: KeychainSecretStore.Failure(status: errSecMissingEntitlement)) { try store.read("key") }
        #expect(throws: KeychainSecretStore.Failure(status: errSecMissingEntitlement)) { try store.write("key", Data("first".utf8)) }
    }
    #endif
}
#endif
