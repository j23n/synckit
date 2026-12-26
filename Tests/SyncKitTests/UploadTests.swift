import Foundation
import Testing
@testable import SyncKit

/// A store that takes a while for each object, as one far away does, and that
/// notes what goes into it.
actor FarStore: ObjectStore {
    private let base: any ObjectStore
    private var now = 0, taken = 0
    private(set) var most = 0
    private(set) var blobs: [String] = []
    /// The same in the order in which they set out.
    private(set) var begun: [String] = []
    var failsAt: Int?
    /// Holds the first objects until this many are on their way at once. A busy
    /// computer may not start the second before the first has gone through.
    var gathers = 0
    private let limit: BatchLimit
    /// How many blobs came in each call for several.
    private(set) var batches: [Int] = []

    init(_ base: any ObjectStore, limit: BatchLimit = .one) { (self.base, self.limit) = (base, limit) }

    func batchLimit() -> BatchLimit { limit }

    func create(_ objects: [NewObject]) async -> [Result<Void, any Error>] {
        batches.append(objects.count)
        if let action = before {
            before = nil
            await action()
        }
        var results: [Result<Void, any Error>] = []
        for object in objects {
            do { results.append(.success(try await create(object.name, object.data))) } catch { results.append(.failure(error)) }
        }
        return results
    }

    private var before: (@Sendable () async -> Void)?
    func beforeNextBatch(_ action: @escaping @Sendable () async -> Void) { before = action }

    func fail(at count: Int?) { failsAt = count }
    func gather(_ count: Int) { gathers = count }

    func create(_ name: String, _ data: Data) async throws {
        guard name.hasPrefix("blob/") else { return try await base.create(name, data) }
        begun.append(name)
        now += 1
        most = max(most, now)
        defer { now -= 1 }
        try await Task.sleep(for: .milliseconds(20))
        for _ in 0..<1000 where most < gathers { try await Task.sleep(for: .milliseconds(20)) }
        if let failsAt, taken >= failsAt { throw ObjectStoreError.unavailable("No connection") }
        taken += 1
        try await base.create(name, data)
        blobs.append(name)
    }

    func list(_ prefix: String) async throws -> [String] { try await base.list(prefix) }
    func get(_ name: String) async throws -> Data { try await base.get(name) }
    func delete(_ name: String) async throws { try await base.delete(name) }
}

@Suite struct UploadTests {
    private func device(limit: BatchLimit = .one) async throws -> (TestDevice, FarStore) {
        let store = FarStore(FolderObjectStore(folder: try temporaryFolder()), limit: limit), mac = try TestDevice("Mac", store, TestClock())
        try await mac.engine.start(savedCode: RecoveryCode())
        return (mac, store)
    }

    @Test func smallOnesGoFirstSideBySide() async throws {
        let (mac, store) = try await device()
        var references: [BlobReference] = []
        for (number, size) in [900_000, 100, 800_000, 200, 300, 400].enumerated() {
            references.append(try await mac.engine.attach(content(size, seed: UInt8(number)), to: entityID("photo:\(number)"), as: "file"))
        }
        try await mac.sync()
        await store.gather(3)
        #expect(try await mac.engine.uploadBlobs(atOnce: 3) == 6)
        #expect(await store.most == 3)
        // The vault's ID comes after `blob/` in the store.
        func isSmall(_ name: String) -> Bool { [1, 3, 4, 5].contains { name.hasSuffix(references[$0].objectName(1).dropFirst("blob".count)) } }
        // Nothing goes on before three are on their way, so those are the first
        // three. The order of the rest depends on which of them is through first.
        #expect(await store.begun.prefix(3).allSatisfy(isSmall))
        #expect(await store.blobs.count == 6)
        #expect(try await mac.engine.blobsToUpload().isEmpty)
    }

    @Test func goesOnAfterAFailure() async throws {
        let (mac, store) = try await device()
        for number in 0..<8 { _ = try await mac.engine.attach(content(100, seed: UInt8(number)), to: entityID("photo:\(number)"), as: "file") }
        try await mac.sync()
        await store.fail(at: 3)
        await #expect(throws: ObjectStoreError.self) { try await mac.engine.uploadBlobs() }
        await store.fail(at: nil)
        let left = try await mac.engine.blobsToUpload().count
        #expect((5...8).contains(left))
        #expect(try await mac.engine.uploadBlobs() == left)
        #expect(await Set(store.blobs).count == 8)
    }

    @Test func aLostOneHoldsUpNoOther() async throws {
        let (mac, _) = try await device()
        let lost = try await mac.engine.attach(content(100, seed: 1), to: entityID("photo:1"), as: "file")
        _ = try await mac.engine.attach(content(200, seed: 2), to: entityID("photo:2"), as: "file")
        try await mac.sync()
        try FileManager.default.removeItem(at: mac.engine.file(lost).url)
        await #expect(throws: SyncError.contentLost(lost)) { try await mac.engine.uploadBlobs() }
        #expect(try await mac.engine.blobsToUpload() == [lost])
    }

    /// What went up of a batch isn't sent again.
    @Test func aBatchGoesOnAfterAFailure() async throws {
        let (mac, store) = try await device(limit: BatchLimit(count: 10, bytes: 100_000))
        for number in 0..<25 { _ = try await mac.engine.attach(content(100, seed: UInt8(number)), to: entityID("photo:\(number)"), as: "file") }
        try await mac.sync()
        await store.fail(at: 6)
        await #expect(throws: ObjectStoreError.self) { try await mac.engine.uploadBlobs(atOnce: 1) }
        #expect(try await mac.engine.blobsToUpload().count == 19)
        await store.fail(at: nil)
        #expect(try await mac.engine.uploadBlobs(atOnce: 1) == 19)
        #expect(await store.batches == [10, 10, 9])
        #expect(await Set(store.blobs).count == 25)
        #expect(await store.blobs.count == 25)
    }

    /// One whose content is gone, and one that the store has something else
    /// for, hold up nothing else in their batch.
    @Test func oddOnesInABatchGoAlone() async throws {
        let (mac, store) = try await device(limit: BatchLimit(count: 10, bytes: 100_000))
        var references: [BlobReference] = []
        for number in 0..<6 { references.append(try await mac.engine.attach(content(100 + number, seed: 1), to: entityID("photo:\(number)"), as: "file")) }
        try await mac.sync()
        try FileManager.default.removeItem(at: mac.engine.file(references[2]).url)
        // It gets there after the engine has looked at what the store has.
        let objects = try #require(await mac.engine.session?.objects), taken = references[4].objectName(1)
        await store.beforeNextBatch { try? await objects.create(taken, Data("else".utf8)) }
        await #expect(throws: SyncError.contentLost(references[2])) { try await mac.engine.uploadBlobs() }
        #expect(try await mac.engine.blobsToUpload() == [references[2]])
        #expect(try await mac.engine.evict(references[4]))
        try await mac.engine.download(references[4])
        #expect(try await mac.engine.read(references[4]) == content(104, seed: 1))
    }

    /// The chunks of a large file go up several at once, and only what's
    /// missing after a stop.
    @Test func chunksGoTogether() async throws {
        let (mac, store) = try await device(limit: BatchLimit(count: 10, bytes: 9_000_000))
        let video = content(18_000_000, seed: 1), reference = try await mac.engine.attach(video, to: entityID("photo:1"), as: "file")
        try await mac.sync()
        await store.fail(at: 4)
        await #expect(throws: ObjectStoreError.self) { try await mac.engine.uploadBlobs() }
        await store.fail(at: nil)
        #expect(try await mac.engine.uploadBlobs() == 1)
        // The list and five chunks. The fourth object was sent, the fifth not.
        #expect(await store.batches == [3, 2, 2])
        #expect(await store.blobs.count == 6)
        #expect(try await mac.engine.evict(reference))
        try await mac.engine.download(reference)
        #expect(try await mac.engine.read(reference) == video)
    }
}
