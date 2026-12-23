import Automerge
import Foundation
import Testing
@testable import SyncKit

/// iCloud Drive as one device sees it: what it writes is here at once and
/// goes up later, in any order; what others wrote shows up late.
final class RoughStore: ObjectStore, @unchecked Sendable {
    let base: MemoryStore
    private let lock = NSLock()
    private var random: Seeded
    private var visible: Set<String>
    private var here: [String: Data] = [:]
    private var isRough = true
    private var countdown: Int?
    init(_ base: MemoryStore, seed: Int) { self.base = base; random = Seeded(seed); visible = Set(base.all.keys) }

    func calm() { lock.withLock { isRough = false; goUp() } }
    func stop(after count: Int?) { lock.withLock { countdown = count } }
    private func goUp() {
        for (name, data) in here.sorted(by: { $0.key < $1.key }) where !isRough || Int.random(in: 0..<4, using: &random) == 0 {
            if base.all[name] == nil { base.all[name] = data }
            here[name] = nil
        }
    }
    func tick() { lock.withLock { goUp() } }
    private func count() throws {
        guard let left = countdown else { return }
        if left == 0 { throw Stopped() }
        countdown = left - 1
    }
    private func shows(_ name: String) -> Bool {
        if !visible.contains(name), !isRough || Int.random(in: 0..<3, using: &random) == 0 { visible.insert(name) }
        return visible.contains(name)
    }
    func list(_ prefix: String) async throws -> [String] {
        let names = try await base.list(prefix).sorted()
        return lock.withLock { Array(Set(names.filter(shows)).union(here.keys.filter { $0.hasPrefix(prefix) })) }
    }
    func get(_ name: String) async throws -> Data {
        if let own = lock.withLock({ here[name] }) { return own }
        guard lock.withLock({ shows(name) }) else { throw ObjectStoreError.notFound(name) }
        return try await base.get(name)
    }
    func create(_ name: String, _ data: Data) async throws {
        try lock.withLock {
            try count()
            if here[name] != nil || (visible.contains(name) && base.all[name] != nil) { throw ObjectStoreError.alreadyExists(name) }
            here[name] = data
            visible.insert(name)
            if !isRough { goUp() }
        }
    }
    func delete(_ name: String) async throws {
        try lock.withLock { try count(); here[name] = nil }
        try await base.delete(name)
    }
    func isStored(_ name: String) async throws -> Bool { lock.withLock { here[name] == nil && base.all[name] != nil } }
}

/// Random histories of four devices, each with its own late view of the
/// store. `ROUGH_DAMAGE=1` also loses and damages objects, `ROUGH_FIGHTS=1` lets
/// devices remove each other and join again, and `ROUGH_JUMPS=1` lets weeks
/// pass. `ROUGH_STEPS` sets how long each is, and `SYNCKIT_SEED` and
/// `SYNCKIT_CHAOS` which run.
@Suite struct RoughTests {
    private static let env = ProcessInfo.processInfo.environment
    private static let rounds = env["SYNCKIT_CHAOS"].flatMap(Int.init) ?? 4
    private static let first = env["SYNCKIT_SEED"].flatMap(Int.init) ?? 0
    private static let damage = env["ROUGH_DAMAGE"] != nil, fights = env["ROUGH_FIGHTS"] != nil, steps = env["ROUGH_STEPS"].flatMap(Int.init) ?? 100
    private static let jumps = env["ROUGH_JUMPS"] != nil

    private func softPair(_ new: TestDevice, _ existing: TestDevice, _ vault: TestVault) async throws {
        let code = PairingCode(app: testApp.id), offered = vault.clock.now
        try await new.engine.requestToJoin(with: code, keepingEdits: true)
        var isApproved = false
        for _ in 0..<100 {
            (new.store as? RoughStore)?.tick()
            (existing.store as? RoughStore)?.tick()
            let progress = try await new.engine.continueJoining(with: code)
            if progress == .joined { return }
            if case .confirm = progress { try await new.engine.confirmJoining(with: code) }
            if !isApproved, let request = try await existing.engine.joinRequest(for: code, offeredAt: offered) {
                try await existing.engine.approve(request, for: code, offeredAt: offered)
                isApproved = true
            }
        }
        await new.engine.cancelJoining()
    }

    private static func fields(_ device: TestDevice) async throws -> Set<String> {
        var result: Set<String> = []
        for id in try await device.engine.entities(kind: "person") {
            for key in try await device.engine.read(id, { $0.keys(obj: .ROOT) }) ?? [] { result.insert("\(id)/\(key)") }
        }
        return result
    }

    @Test(arguments: first..<first + rounds) func roughStore(seed: Int) async throws {
        var random = Seeded(seed + 31)
        let vault = TestVault()
        var devices: [TestDevice] = [], stores: [RoughStore] = [], backups: [Int: URL] = [:], photos: [EntityID] = [], refs: [(EntityID, BlobReference)] = []
        /// Files that went with a backup's restoring, perhaps before they went
        /// up.
        var gone: Set<BlobReference> = []
        for index in 0..<4 {
            let store = RoughStore(vault.store, seed: seed * 10 + index + 1)
            store.calm()
            stores.append(store)
            devices.append(try TestDevice("D\(index)", store, vault.clock))
        }
        try await devices[0].engine.start(savedCode: vault.code)
        for index in 1..<4 { try await vault.pair(devices[index], via: devices[0], keepingEdits: true) }
        try await vault.settle(devices)
        for index in stores.indices { stores[index] = RoughStore(vault.store, seed: seed * 10 + index + 1) }
        // Same folder, rough store.
        var rough: [TestDevice] = []
        for index in 0..<4 {
            let copy = try await devices[index].backup()
            let device = try TestDevice("D\(index)", stores[index], vault.clock)
            for name in devices[index].secrets.names { try device.secrets.write(name, devices[index].secrets.read(name)!) }
            await devices[index].engine.close()
            try await device.restore(copy)
            rough.append(device)
        }
        devices = rough

        func tolerant(_ body: () async throws -> Void) async throws {
            do { try await body() } catch let error where error is SyncError || error is ObjectStoreError || error is Stopped {}
        }
        func check(_ index: Int, _ before: Set<String>, _ what: String) async throws {
            let after = try await Self.fields(devices[index])
            #expect(before.isSubset(of: after), "seed \(seed): D\(index) lost \(before.subtracting(after)) by \(what)")
        }
        for step in 0..<Self.steps {
            let index = Int.random(in: 0..<4, using: &random), device = devices[index], phase = await device.engine.phase
            for store in stores { store.tick() }
            let before = try await Self.fields(device)
            switch Int.random(in: 0..<24, using: &random) {
            case 0..<5 where phase == .on:
                try await device.set("person:\(step % 4)", "v\(step)", "\(step)")
            case 5 where phase == .on, 6 where phase == .on:
                let photo = EntityID.random(kind: "photo")!
                try await tolerant {
                    let reference = try await device.engine.attach(device.file(40 + step), to: photo, as: "o")
                    refs.append((photo, reference))
                    photos.append(photo)
                }
            case 7 where phase == .on:
                if let photo = photos.randomElement(using: &random) { try await tolerant { try await device.engine.delete(photo) } }
            case 8 where phase == .on:
                // Edits a photo: brings it back if someone deleted it.
                if let photo = photos.randomElement(using: &random), try await device.engine.entities(kind: "photo").contains(photo) {
                    try await tolerant { try await device.set(photo.description, "p\(step)", "x") }
                }
            case 9:
                for (_, reference) in refs.suffix(6) { try await tolerant { try await device.engine.download(reference) } }
            case 10: for (_, reference) in refs { try await tolerant { if device.engine.isOnDevice(reference) { _ = try await device.engine.evict(reference) } } }
            case 11: backups[index] = try await device.backup()
            case 12:
                guard let backup = backups.removeValue(forKey: index) else { continue }
                let files = refs.map(\.1).filter(device.engine.isOnDevice)
                try await device.restore(backup)
                gone.formUnion(files.filter { !device.engine.isOnDevice($0) })
                continue
            case 13:
                stores[index].stop(after: Int.random(in: 0..<6, using: &random))
                do { _ = try await device.sync() } catch {}
                stores[index].stop(after: nil)
                try await device.restart()
            case 14, 15: vault.clock.advance(days: Self.jumps ? [0.3, 1.3, 1.3, 8, 31].randomElement(using: &random)! : 1.3)
            case 19 where phase == .on:
                guard let (_, reference) = refs.randomElement(using: &random) else { continue }
                try await tolerant { try await device.set("album:\(step % 2)", "blob.x\(step % 3)", reference.description) }
            case 20 where phase == .on:
                try await tolerant { try await device.engine.edit(entityID("album:\(step % 2)")) { try $0.delete(obj: .ROOT, key: "blob.x\(step % 3)") } }
            case 21 where Self.fights && phase != .on && step % 2 == 0:
                for other in devices where other !== device {
                    guard await other.engine.phase == .on else { continue }
                    try await tolerant { try await softPair(device, other, vault) }
                    break
                }
            case 16 where Self.damage:
                let kinds = ["log", "snap", "snap", "seen", "blob", "keys", "ack"], kind = kinds.randomElement(using: &random)!
                guard let name = vault.store.names(kind).randomElement(using: &random) else { continue }
                if Bool.random(using: &random) { vault.store.all[name] = nil } else if kind != "seen" { vault.store.all[name]?[200] ^= 1 }
            case 17 where Self.fights && phase == .on:
                let other = Int.random(in: 0..<4, using: &random)
                guard other != index else { continue }
                try await tolerant { try await device.engine.remove(await devices[other].id) }
            case 18 where Self.fights:
                for id in await device.engine.state.heldFor { try await device.engine.trust(id) }
            default:
                try await tolerant { try await device.sync() }
                try await tolerant { try await device.engine.uploadBlobs() }
            }
            try await check(index, before, "step \(step)")
        }
        for store in stores { store.calm() }
        var expected: Set<String> = []
        for device in devices { expected.formUnion(try await Self.fields(device)) }
        let isFight = Self.fights
        var held: Set<BlobReference> = []
        // What only something deleted refers to may go.
        for device in devices {
            for id in try await device.engine.entities() {
                held.formUnion(try await device.engine.main.entity(id)?.references.filter(device.engine.isOnDevice) ?? [])
            }
        }
        var main = 0
        for (index, device) in devices.enumerated().reversed() { if await device.engine.phase == .on { main = index } }
        for round in 0..<20 {
            for (index, device) in devices.enumerated() {
                let before = try await Self.fields(device)
                var isIn = true
                do {
                    var report = try await device.sync()
                    for id in report.heldFor { try await device.engine.trust(id) }
                    if !report.heldFor.isEmpty { report = try await device.sync() }
                    isIn = !report.isLeftOut
                    if isFight, index == main, round > 1, round < 7, report.isKeyringDisputed || !isIn {
                        try await device.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true)
                        isIn = true
                    }
                } catch SyncError.removed, SyncError.notSetUp { isIn = false } catch SyncError.keyringStalemate where isFight { isIn = false }
                if isFight, !isIn, index == main, round > 1, round < 7 {
                    try await device.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true)
                    isIn = true
                }
                if !isIn, round > 2, round < 14 {
                    var helper: TestDevice?
                    for other in [devices[main]] + devices where other !== device { if await other.engine.phase == .on, (try? await other.sync())?.isLeftOut == false { helper = other; break } }
                    if let helper { try await vault.pair(device, via: helper, keepingEdits: true) } else {
                        try await device.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true)
                    }
                }
                try await check(index, before, "round \(round)")
                try await tolerant { try await device.engine.uploadBlobs() }
                if isIn { for reference in try await device.engine.blobsElsewhere() { _ = try? await device.engine.download(reference) } }
            }
            vault.clock.advance(days: 1.5)
        }
        for (index, device) in devices.enumerated() {
            let lost = expected.subtracting(try await Self.fields(device))
            #expect(lost.isEmpty, "seed \(seed): D\(index) lacks \(lost)")
            #expect(await device.engine.phase == .on, "seed \(seed) D\(index)")
            #expect(try await device.engine.hasUnsentEdits() == false, "seed \(seed) D\(index)")
            var left: [BlobReference] = []
            for blob in try await device.engine.blobsToUpload() where try await device.engine.main.isReferenced(blob.description) { left.append(blob) }
            #expect(left.isEmpty, "seed \(seed) D\(index) \(left.map { ($0.random.prefix(6), device.engine.isOnDevice($0)) })")
        }
        let contents = try await devices[0].contents()
        for device in devices.dropFirst() {
            let other = try await device.contents()
            for key in Set(contents.keys).union(other.keys) where contents[key] != other[key] {
                Issue.record("seed \(seed) \(device.name) \(key) \(other[key] ?? "nil") D0 \(contents[key] ?? "nil")") }
        }
        for blob in try await devices[0].engine.main.referencedBlobs() {
            guard let reference = BlobReference(blob), held.contains(reference) else { continue }
            for device in devices where (try? await device.blob(reference))?.count != reference.size { Issue.record("seed \(seed): \(device.name) can't get \(reference)") }
        }
        for (id, reference) in refs {
            guard try await devices[0].engine.entities(kind: "photo").contains(id) else { continue }
            var holder = false
            for device in devices where device.engine.isOnDevice(reference) { holder = true }
            let whole = reference.objectNames.allSatisfy { name in vault.store.names("blob").contains { $0.hasSuffix(name.split(separator: "/").dropFirst().joined(separator: "/")) } }
            if holder && !whole { Issue.record("seed \(seed): \(reference) isn't in the store") }
            if !holder && !whole, !Self.damage, !gone.contains(reference) { Issue.record("seed \(seed): \(reference) is gone; refs \(id)") }
        }
    }
}
