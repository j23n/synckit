import Foundation
import Testing
@testable import SyncKit

/// A store that takes a while over everything, and now and then can't be
/// reached, before or after it did what it was asked.
private final class SlowStore: ObjectStore, @unchecked Sendable {
    private let base: MemoryStore
    private let lock = NSLock()
    private var random: Seeded
    private var fails = false

    init(_ base: MemoryStore, seed: Int) { (self.base, random) = (base, Seeded(seed)) }

    func fail(_ fails: Bool) { lock.withLock { self.fails = fails } }

    private func wait() async throws {
        let (length, failure) = lock.withLock { (Int.random(in: 0..<4, using: &random), fails && Int.random(in: 0..<60, using: &random) == 0) }
        if length == 1 { await Task.yield() } else if length > 1 { try? await Task.sleep(for: .microseconds(300 * length)) }
        if failure { throw ObjectStoreError.unavailable("offline") }
    }

    func list(_ prefix: String) async throws -> [String] { try await wait(); return try await base.list(prefix) }
    func get(_ name: String) async throws -> Data { try await wait(); return try await base.get(name) }
    func create(_ name: String, _ data: Data) async throws { try await wait(); try await base.create(name, data); try await wait() }
    func delete(_ name: String) async throws { try await wait(); try await base.delete(name) }
}

/// Everything an app may call, all at once.
@Suite struct StressTests {
    private static let rounds = ProcessInfo.processInfo.environment["SYNCKIT_CHAOS"].flatMap(Int.init) ?? 6
    private static let first = ProcessInfo.processInfo.environment["SYNCKIT_SEED"].flatMap(Int.init) ?? 0

    @Test(arguments: first..<first + rounds) func callsThatOverlapLoseNothing(seed: Int) async throws {
        let vault = TestVault(), stores = (0..<4).map { SlowStore(vault.store, seed: seed * 10 + $0 + 1) }
        let devices = try stores.enumerated().map { try TestDevice("Device \($0)", $1, vault.clock) }, joining = devices[3]
        try await devices[0].engine.start(savedCode: vault.code)
        for device in devices[1...2] { try await vault.pair(device, via: devices[0]) }
        try await vault.settle(Array(devices[0...2]))
        // In some, one goes back to a backup first.
        let backup = try await devices[1].backup()
        try await devices[1].set("person:all", "before", "x")
        try await devices[1].sync()
        if seed % 3 == 0 { try await devices[1].restore(backup) }
        for store in stores { store.fail(seed % 2 == 0) }
        let photos = (0..<5).map { _ in EntityID.random(kind: "photo")! }

        let written = await withTaskGroup(of: [String].self) { group in
            for (index, device) in devices[0...2].enumerated() {
                for worker in 0..<4 {
                    group.addTask { await Self.work(on: device, photos, "\(index)-\(worker)", Seeded(seed * 1000 + index * 10 + worker + 1)) }
                }
            }
            group.addTask {
                try? await joining.set("person:all", "joined", "x")
                await Self.join(joining, via: devices[0], vault.clock.now)
                return ["joined"]
            }
            if seed % 4 == 1 {
                group.addTask {
                    let new = RecoveryCode()
                    for _ in 0..<4 where (try? await devices[2].engine.changeRecoveryCode(from: vault.code, to: new)) == nil {}
                    return []
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }

        for store in stores { store.fail(false) }
        if await joining.engine.phase == .off { try await vault.pair(joining, via: devices[0], keepingEdits: true) }
        for _ in 0..<5 {
            for device in devices {
                try await device.sync()
                try await device.engine.uploadBlobs()
            }
            vault.clock.advance(days: 1)
        }
        try await vault.settle(devices)
        try await expectSame(devices, "seed \(seed)")
        for device in devices {
            for field in written { #expect(try await device.value("person:all", field) == "x", "seed \(seed): \(device.name) lost \(field)") }
            for id in try await device.engine.entities() {
                for reference in try await device.engine.blobs(of: id).values {
                    #expect(try Data(contentsOf: await device.engine.download(reference)).count == reference.size, "seed \(seed)")
                }
            }
            #expect(try await device.engine.hasUnsentEdits() == false)
        }
        #expect(await devices[0].engine.devices().count == 4, "seed \(seed)")
    }

    /// Returns the fields it wrote.
    private static func work(on device: TestDevice, _ photos: [EntityID], _ name: String, _ seeded: Seeded) async -> [String] {
        var random = seeded, written: [String] = []
        for step in 0..<12 {
            let photo = photos.randomElement(using: &random)!, references = Array(((try? await device.engine.blobs(of: photo)) ?? [:]).values)
            switch Int.random(in: 0..<12, using: &random) {
            case 0..<3: if let report = try? await device.engine.sync() { try? await device.engine.handled(report) }
            case 3:
                let sync = Task { try await device.engine.sync() }
                await Task.yield()
                sync.cancel()
                _ = try? await sync.value
            case 4..<6:
                let field = "\(name)-\(step)"
                if (try? await device.set("person:all", field, "x")) != nil { written.append(field) }
            case 6..<8:
                let size = Int.random(in: 0..<3000, using: &random)
                _ = try? await device.engine.attach(device.file(size, seed: UInt8(step)), to: photo, as: "a\(step % 3)")
            case 8: _ = try? await device.engine.uploadBlobs()
            case 9: for reference in references { _ = try? await device.engine.evict(reference) }
            case 10: if step > 9 { try? await device.engine.delete(photo) }
            default:
                for reference in references {
                    let download = Task { try await device.engine.download(reference) }
                    if step % 2 == 0 { download.cancel() }
                    _ = try? await download.value
                }
            }
        }
        return written
    }

    private static func join(_ new: TestDevice, via existing: TestDevice, _ now: Date) async {
        let code = PairingCode(app: testApp.id)
        for _ in 0..<5 where (try? await new.engine.requestToJoin(with: code, keepingEdits: true)) == nil {}
        for _ in 0..<60 {
            if let request = try? await existing.engine.joinRequest(for: code, offeredAt: now) {
                try? await existing.engine.approve(request, for: code, offeredAt: now)
            }
            let progress = try? await new.engine.continueJoining(with: code)
            if progress == .joined { return }
            if case .confirm? = progress { try? await new.engine.confirmJoining(with: code) }
        }
    }
}
