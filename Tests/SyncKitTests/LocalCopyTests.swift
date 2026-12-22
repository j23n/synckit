import Foundation
import Testing
@testable import SyncKit

/// What's on the device's own disk (docs/FORMAT.md, "On the device").
@Suite struct LocalCopyTests {
    private func open(_ folder: URL, _ secrets: MemorySecrets, _ vault: TestVault) throws -> SyncEngine {
        try SyncEngine(app: testApp, folder: folder, store: vault.store, secrets: secrets, deviceName: "Mac", deviceKind: "mac", usesEnclave: false)
    }

    /// Every file in the folder, also while the engine has it open.
    @Test func nothingInTheFolderIsReadable() async throws {
        let vault = TestVault(), mac = try await vault.first(), phone = try vault.device("iPhone")
        try await vault.pair(phone, via: mac)
        let secret = Data("Plainly readable".utf8), source = mac.folder.appendingPathComponent("source")
        try (secret + content(5_000_000, seed: 1) + secret).write(to: source)
        try await mac.set("person:ada", "name", "Plainly readable")
        let reference = try await mac.engine.attach(source, to: entityID("person:ada"), as: "avatar")
        try FileManager.default.removeItem(at: source)
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await phone.sync()
        try await phone.engine.download(reference)
        for device in [mac, phone] {
            for isOpen in [true, false] {
                if !isOpen { await device.engine.close() }
                var count = 0
                for file in try files(in: device.folder) {
                    let data = try Data(contentsOf: file)
                    #expect(data.range(of: secret) == nil && data.range(of: Data("SQLite format".utf8)) == nil, "\(file.lastPathComponent)")
                    count += data.isEmpty ? 0 : 1
                }
                #expect(count >= 2)
            }
        }
    }

    /// Lists them outside the async tests, where macOS has no enumerator.
    private func files(in folder: URL) throws -> [URL] {
        try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }
    }

    /// Content from memory makes the same blob as a file, at each size where
    /// the number of chunks changes.
    @Test(arguments: [0, 1, BlobReference.chunkSize, BlobReference.chunkSize + 1]) func contentFromMemoryIsLikeAFile(size: Int) async throws {
        let mac = try await TestVault().first(), id = entityID("person:ada"), content = content(size, seed: 5)
        // A slice doesn't start at 0.
        let reference = try await mac.engine.attach((Data([1, 2]) + content).dropFirst(2), to: id, as: "avatar")
        let source = mac.folder.appendingPathComponent("source")
        try content.write(to: source)
        let other = try await mac.engine.attach(source, to: id, as: "copy")
        #expect(reference.size == size && (reference.size, reference.hash) == (other.size, other.hash))
        #expect(try await mac.engine.read(reference) == content)
    }

    /// The folder came to another device, whose `SecretStore` has no key to it
    /// or one of its own. Nothing is changed or deleted, so that the right key
    /// still opens it.
    @Test(arguments: [false, true]) func aFolderWithoutItsKeyDoesntOpen(hasAnother: Bool) async throws {
        let vault = TestVault(), mac = try await vault.first(), secrets = MemorySecrets()
        try await mac.set("person:ada", "note", "Not sent")
        let reference = try await mac.engine.attach(mac.file(100), to: entityID("person:ada"), as: "avatar")
        if hasAnother { try secrets.write(LocalKey.name, Data(repeating: 7, count: 32)) }
        await mac.engine.close()
        for _ in 0..<2 { #expect(throws: SyncError.unreadableCopy) { try open(mac.folder, secrets, vault) } }
        #expect(secrets.names == (hasAnother ? [LocalKey.name] : []))
        try await mac.restart()
        #expect(try await mac.value("person:ada", "note") == "Not sent")
        #expect(try await mac.engine.read(reference) == content(100, seed: 1))
    }

    /// A locked Keychain throws. No new key may replace the one it holds.
    @Test func aLockedKeychainChangesNothing() async throws {
        struct Locked: SecretStore {
            func read(_ name: String) throws -> Data? { throw Stopped() }
            func write(_ name: String, _ data: Data) throws { Issue.record("wrote \(name)") }
            func remove(_ name: String) throws { Issue.record("removed \(name)") }
        }
        let vault = TestVault(), folder = try temporaryFolder()
        for _ in 0..<2 {
            #expect(throws: Stopped.self) {
                try SyncEngine(app: testApp, folder: folder, store: vault.store, secrets: Locked(), deviceName: "Mac", deviceKind: "mac", usesEnclave: false)
            }
        }
        try await open(folder, MemorySecrets(), vault).close()
    }

    /// Two folders may share a `SecretStore`.
    @Test func aSecondFolderKeepsTheKey() async throws {
        let vault = TestVault(), mac = try vault.device("Mac")
        try await mac.set("person:ada", "name", "Ada")
        try await open(temporaryFolder(), mac.secrets, vault).close()
        try await mac.restart()
        #expect(try await mac.value("person:ada", "name") == "Ada")
    }

    @Test func partsOfABlobCanBeRead() async throws {
        let mac = try TestVault().device("Mac"), chunk = BlobReference.chunkSize, size = 2 * chunk + 100, whole = content(size, seed: 3)
        let reference = try await mac.engine.attach(mac.file(size, seed: 3), to: entityID("album:a"), as: "video")
        for range in [0..<0, 0..<1, 5..<5, chunk - 2..<chunk + 2, chunk..<2 * chunk, 10..<size, size - 1..<size, size..<size, 0..<size, 7..<size + 50, size + 1..<size + 9] {
            #expect(try await mac.engine.read(reference, in: range) == whole[range.clamped(to: 0..<size)], "\(range)")
        }
        let copy = mac.folder.appendingPathComponent("copy")
        try await mac.engine.export(reference, to: copy)
        #expect(try Data(contentsOf: copy) == whole)
        // It never writes over a file.
        await #expect(throws: (any Error).self) { try await mac.engine.export(reference, to: copy) }
        #expect(try Data(contentsOf: copy) == whole)

        let empty = try await mac.engine.attach(mac.file(0), to: entityID("album:a"), as: "empty")
        #expect(try await mac.engine.read(empty).isEmpty)
    }

    enum Damage: CaseIterable { case changed, cut, cutAfterAChunk, swapped, another }

    /// A file that isn't what was written is never taken for the content.
    @Test(arguments: Damage.allCases) func aDamagedFileIsNoticed(_ damage: Damage) async throws {
        let mac = try TestVault().device("Mac"), size = 2 * BlobReference.chunkSize, sealed = BlobFile.sealedChunkSize
        let reference = try await mac.engine.attach(mac.file(size), to: entityID("album:a"), as: "a")
        let other = try await mac.engine.attach(mac.file(size), to: entityID("album:a"), as: "b")
        let file = SyncEngine.blobFile(mac.folder, reference.fileName)
        var data = try Data(contentsOf: file)
        switch damage {
        case .changed: data[sealed + 100] ^= 1
        case .cut: data.removeLast()
        case .cutAfterAChunk: data = data.prefix(sealed)
        case .swapped: data = data.suffix(sealed) + data.prefix(sealed)
        case .another: data = try Data(contentsOf: SyncEngine.blobFile(mac.folder, other.fileName))
        }
        try data.write(to: file)
        await #expect(throws: SyncError.contentLost(reference)) { try await mac.engine.read(reference) }
        let copy = mac.folder.appendingPathComponent("copy")
        await #expect(throws: SyncError.contentLost(reference)) { try await mac.engine.export(reference, to: copy) }
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        try FileManager.default.removeItem(at: file)
        await #expect(throws: SyncError.notDownloaded(reference)) { try await mac.engine.read(reference) }
        await #expect(throws: SyncError.notDownloaded(reference)) { try await mac.engine.export(reference, to: copy) }
    }
}
