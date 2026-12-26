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

    /// Nor must a folder that is there but can't be looked into.
    @Test func coordinatedAccess_throwsWhenTheFolderCantBeReached() async throws {
        let anchor = try temporaryFolder(), folder = anchor.appendingPathComponent("Sync")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: anchor.path)
            try? FileManager.default.removeItem(at: anchor)
        }
        let access = CoordinatedFolderAccess(inside: anchor)
        #expect(try await access.createFile(at: folder.appendingPathComponent("log/a/1"), with: Data("one".utf8)))
        #expect(try await access.listFiles(in: folder) == ["log/a/1"])
        // The anchor can still be listed, but nothing in it can be reached.
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: anchor.path)
        await #expect(throws: (any Error).self) { try await access.listFiles(in: folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: anchor.path)
        #expect(try await access.listFiles(in: folder) == ["log/a/1"])
    }

    /// Outside iCloud Drive, nobody says whether a file is up. Nothing waits
    /// for it, but a device keeps its own copy.
    @Test func coordinatedAccess_confirmsNothingInAnOrdinaryFolder() async throws {
        let anchor = try temporaryFolder(), url = anchor.appendingPathComponent("1")
        defer { try? FileManager.default.removeItem(at: anchor) }
        let access = CoordinatedFolderAccess(inside: anchor)
        #expect(try await access.createFile(at: url, with: Data("one".utf8)))
        #expect(try await access.isUploaded(at: url))
        #expect(try await !access.isConfirmed(at: url))
        try await access.dropCopy(of: url)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!PickedFolderReach().tellsUploads(anchor))
    }

    @Test func pickedFolder_isFoundAgainWhereItWasMoved() async throws {
        let parent = try temporaryFolder(), music = parent.appendingPathComponent("Music"), moved = parent.appendingPathComponent("Moved")
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: "AppleStoreTests-\(UUID().uuidString)"))
        func places() -> SyncPlaceStore { SyncPlaceStore(cloud: nil, folderName: "Notes Sync", reach: PickedFolderReach(), defaults: defaults) }
        let store = places()
        try store.tryFolder(music)
        try store.makeFolder()
        store.keep()
        try await store.create("log/a/1", Data("one".utf8))
        try FileManager.default.moveItem(at: music, to: moved)
        // While the app runs, and after it started again.
        for store in [store, places()] {
            #expect(try await store.list("log/") == ["log/a/1"])
            #expect(try await store.get("log/a/1") == Data("one".utf8))
            #expect(store.folder?.picked == "Moved")
        }
        try FileManager.default.removeItem(at: moved)
        await #expect(throws: ObjectStoreError.unavailable(SyncPlaceStore.folderGone)) { try await store.list("") }
    }

    /// A file that iCloud Drive hasn't fetched counts under its own name.
    @Test func coordinatedAccess_listsAPlaceholderAsItsFile() async throws {
        let anchor = try temporaryFolder(), folder = anchor.appendingPathComponent("log/a")
        defer { try? FileManager.default.removeItem(at: anchor) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent(".1.icloud"))
        let access = CoordinatedFolderAccess(inside: anchor)
        #expect(try await access.listFiles(in: anchor) == ["log/a/1"])
        #expect(await access.fileExists(at: folder.appendingPathComponent("1")))
        #expect(try await access.createFile(at: folder.appendingPathComponent("1"), with: Data("one".utf8)) == false)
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
        let hasty = CoordinatedFolderAccess(inside: anchor, lockPatience: 0.5)
        let error = await #expect(throws: CocoaError.self) { try await hasty.createFile(at: url, with: Data("one".utf8)) }
        #expect(error?.code == .userCancelled)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        isDone.signal()
        #expect(try await CoordinatedFolderAccess(inside: anchor).createFile(at: url, with: Data("one".utf8)))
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

    // What follows uses keychains of its own, because a test isn't signed
    // and so can't use the device's Keychain.

    @Test func keychain_withAProfile_usesOnlyTheDevicesKeychain() throws {
        let device = TestKeychain(), login = TestKeychain()
        let store = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: false, device: device, login: login, mayUseDevice: true)
        #expect(try store.read("key") == nil)
        try store.write("key", Data("first".utf8))
        #expect(try store.read("key") == Data("first".utf8))
        #expect(device.items == ["app/key": Data("first".utf8)])
        #expect(login.items.isEmpty)
        try store.remove("key")
        #expect(try store.read("key") == nil)
        try store.remove("key")
    }

    /// An older build without a profile kept the secret in the login
    /// keychain. It must not look missing to the first build with one.
    @Test func keychain_withAProfile_movesWhatTheLoginKeychainHolds() throws {
        for fallsBack in [false, true] {
            let device = TestKeychain(), login = TestKeychain()
            let old = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: true, device: device, login: login, mayUseDevice: false)
            try old.write("key", Data("first".utf8))
            #expect(login.items == ["app/key": Data("first".utf8)])

            let new = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: fallsBack, device: device, login: login, mayUseDevice: true)
            #expect(try new.read("key") == Data("first".utf8))
            #expect(device.items == ["app/key": Data("first".utf8)])
            #expect(login.items["app/key"] == nil)
            #expect((login.items[new.noteService + "/key"] != nil) == fallsBack)
            #expect(try new.read("key") == Data("first".utf8))
        }
    }

    /// The secret stays in the login keychain when the device's Keychain
    /// doesn't take it.
    @Test func keychain_withAProfile_keepsWhatItCouldntMove() throws {
        let device = TestKeychain(), login = TestKeychain()
        login.items["app/key"] = Data("first".utf8)
        device.failsWrites = errSecInteractionNotAllowed
        let store = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: true, device: device, login: login, mayUseDevice: true)
        #expect(throws: KeychainSecretStore.Failure(status: errSecInteractionNotAllowed)) { try store.read("key") }
        #expect(login.items == ["app/key": Data("first".utf8)])
    }

    /// A build without a profile can't see what one with a profile saved. The
    /// note tells it, so it never takes such a secret as missing, and never
    /// saves a second one beside it.
    @Test func keychain_withoutAProfile_throwsForWhatTheDevicesKeychainHolds() throws {
        let device = TestKeychain(), login = TestKeychain()
        let signed = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: true, device: device, login: login, mayUseDevice: true)
        try signed.write("key", Data("first".utf8))

        let unsigned = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: true, device: device, login: login, mayUseDevice: false)
        let refused = KeychainSecretStore.Failure(status: errSecMissingEntitlement)
        #expect(throws: refused) { try unsigned.read("key") }
        #expect(throws: refused) { try unsigned.write("key", Data("second".utf8)) }
        #expect(throws: refused) { try unsigned.remove("key") }
        #expect(try unsigned.read("other") == nil)
        #expect(device.items == ["app/key": Data("first".utf8)])

        // Once the secret is removed, the build without a profile may keep
        // one of its own.
        try signed.remove("key")
        #expect(login.items.isEmpty)
        try unsigned.write("key", Data("second".utf8))
        #expect(try unsigned.read("key") == Data("second".utf8))
    }

    /// A login keychain that can't be read says nothing about the secret.
    @Test func keychain_throwsWhenTheLoginKeychainCantBeAsked() throws {
        let device = TestKeychain(), login = TestKeychain()
        login.failsReads = errSecInteractionNotAllowed
        let locked = KeychainSecretStore.Failure(status: errSecInteractionNotAllowed)
        for mayUseDevice in [false, true] {
            let store = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: true, device: device, login: login, mayUseDevice: mayUseDevice)
            #expect(throws: locked) { try store.read("key") }
        }
    }

    /// The note is a help for other builds. A login keychain that doesn't
    /// take it doesn't cost the secret.
    @Test func keychain_withAProfile_writesWithoutTheNote() throws {
        let device = TestKeychain(), login = TestKeychain()
        login.failsWrites = errSecInteractionNotAllowed
        let store = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: true, device: device, login: login, mayUseDevice: true)
        try store.write("key", Data("first".utf8))
        #expect(try store.read("key") == Data("first".utf8))
    }

    /// A leftover in the login keychain would come back with the next read.
    @Test func keychain_withAProfile_removesFromBothKeychains() throws {
        let device = TestKeychain(), login = TestKeychain()
        let store = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: true, device: device, login: login, mayUseDevice: true)
        try store.write("key", Data("first".utf8))
        login.items["app/key"] = Data("older".utf8)
        try store.remove("key")
        #expect(device.items.isEmpty)
        #expect(login.items.isEmpty)
        #expect(try store.read("key") == nil)
    }

    @Test func keychain_withoutALoginKeychain_usesTheDevicesKeychain() throws {
        let device = TestKeychain()
        let store = KeychainSecretStore(service: "app", fallsBackToLoginKeychain: false, device: device, login: nil, mayUseDevice: true)
        #expect(try store.read("key") == nil)
        try store.write("key", Data("first".utf8))
        #expect(try store.read("key") == Data("first".utf8))
        try store.remove("key")
        #expect(device.items.isEmpty)
    }
}

/// A keychain in memory.
private final class TestKeychain: KeychainItems, @unchecked Sendable {
    var items: [String: Data] = [:]
    /// What reading and looking answer with, where set.
    var failsReads: OSStatus?
    var failsWrites: OSStatus?

    func read(service: String, name: String) -> (status: OSStatus, data: Data?) {
        if let failsReads { return (failsReads, nil) }
        guard let data = items[service + "/" + name] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, data)
    }

    func has(service: String, name: String) -> OSStatus {
        read(service: service, name: name).status
    }

    func write(service: String, name: String, _ data: Data) -> OSStatus {
        if let failsWrites { return failsWrites }
        items[service + "/" + name] = data
        return errSecSuccess
    }

    func remove(service: String, name: String) -> OSStatus {
        items.removeValue(forKey: service + "/" + name) == nil ? errSecItemNotFound : errSecSuccess
    }
}
#endif
