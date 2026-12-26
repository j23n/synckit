import Automerge
import Foundation
import Testing
@testable import SyncKit

/// Entities that several devices together made too big (docs/FORMAT.md,
/// "Histories"), with small limits. No device is stolen here.
@Suite struct OverfullTests {
    private static let rounds = ProcessInfo.processInfo.environment["SYNCKIT_CHAOS"].flatMap(Int.init) ?? 8
    private static let first = ProcessInfo.processInfo.environment["SYNCKIT_SEED"].flatMap(Int.init) ?? 0

    static func add(_ device: TestDevice, _ id: EntityID, _ key: String, _ count: Int) async throws {
        try await device.engine.edit(id) { document in
            let text = try document.putObject(obj: .ROOT, key: key, ty: .Text)
            try document.spliceText(obj: text, start: 0, delete: 0, value: String(repeating: "a", count: count))
        }
    }

    /// Three devices that each added a lot to an entity offline.
    static func overfull(_ vault: TestVault, _ id: EntityID, rounds: Int = 4) async throws -> [TestDevice] {
        let devices = try await vault.devices("Mac", "iPad", "iPhone")
        for device in devices { await device.engine.limitHistories(edited: 1000) }
        for device in devices { try await add(device, id, device.name, 950) }
        for _ in 0..<rounds { try await round(devices, vault) }
        return devices
    }

    static func round(_ devices: [TestDevice], _ vault: TestVault, days: Double = 2) async throws {
        for device in devices { try await device.sync() }
        vault.clock.advance(days: days)
    }

    /// The device's database goes back, so it starts over with the next sync.
    static func startOver(_ device: TestDevice) async throws {
        let backup = try await device.backup()
        try await device.set("person:ada", "z", "2")
        try await device.sync()
        try await device.restore(backup)
        await device.engine.limitHistories(edited: 1000)
    }

    /// The Mac left out what the iPhone added, so deleting the entity there
    /// says nothing about that.
    @Test func deletingWhatIsLeftOutElsewhereErasesNothing() async throws {
        let vault = TestVault(), id = entityID("doc:\(UUID().uuidString.lowercased())"), devices = try await Self.overfull(vault, id), mac = devices[0], phone = devices[2]
        try await mac.engine.delete(id)
        for _ in 0..<4 { try await Self.round(devices, vault) }
        #expect(try await mac.engine.entities().contains(id) == false)
        #expect(try await phone.contents()[id.description]?.contains("iPhone") == true)
        #expect(try await phone.sync().tooLarge == [id])

        // Nor when the iPhone starts over.
        try await Self.startOver(phone)
        for _ in 0..<4 { try await Self.round(devices, vault) }
        #expect(try await phone.contents()[id.description]?.contains("iPhone") == true)
    }

    /// Nor does a device erase it that knows nothing of what was left out,
    /// because it started from the Mac's snapshot.
    @Test func aNewDeviceErasesNothingThatOthersHave() async throws {
        let vault = TestVault(), id = entityID("doc:\(UUID().uuidString.lowercased())"), devices = try await Self.overfull(vault, id), mac = devices[0], phone = devices[2]
        try await mac.engine.delete(id)
        try await mac.sync()
        try await mac.engine.writeSnapshot()
        for _ in 0..<2 { try await Self.round(devices, vault) }
        let new = try vault.device("New")
        await new.engine.limitHistories(edited: 1000)
        try await vault.pair(new, via: mac)
        for _ in 0..<6 { try await Self.round(devices + [new], vault, days: 10) }
        #expect(try await phone.contents()[id.description]?.contains("iPhone") == true)
        try await Self.startOver(phone)
        for _ in 0..<4 { try await Self.round(devices + [new], vault) }
        #expect(try await phone.contents()[id.description]?.contains("iPhone") == true)
    }

    /// What a device that starts over reads may say that it was erased.
    @Test func startingOverKeepsWhatAnotherErased() async throws {
        let vault = TestVault(), id = entityID("doc:\(UUID().uuidString.lowercased())"), phone = try await Self.overfull(vault, id)[2]
        try await phone.engine.installErased(id)
        #expect(try await phone.contents()[id.description]?.contains("iPhone") == true)
        #expect(try await phone.sync().tooLarge == [id])
    }

    /// The iPhone adds to it, not knowing that the Mac deletes it. There's no
    /// room for that on the Mac.
    @Test(arguments: [true, false]) func anEditThatDoesntFitIsntLostByADeletion(isRandom: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "iPhone"), mac = devices[0], pad = devices[1], phone = devices[2]
        let id = entityID(isRandom ? "doc:\(UUID().uuidString.lowercased())" : "doc:a")
        for device in devices { await device.engine.limitHistories(edited: 1000) }
        try await mac.set(id.description, "x", "1")
        try await vault.settle(devices)
        for device in devices { try await Self.add(device, id, device.name, 900) }
        for device in [mac, pad, mac] { try await device.sync() }
        try await mac.engine.delete(id)
        try await mac.sync()
        for _ in 0..<4 { try await Self.round(devices.reversed(), vault) }
        #expect(try await phone.contents()[id.description]?.contains("iPhone") == true)
    }

    /// Only the iPhone has what it added. It starts over, because its database
    /// went back, and its snapshot must be one that a new device can read.
    @Test func startingOverKeepsWhatOthersLeftOut() async throws {
        let vault = TestVault(), id = entityID("doc:a"), devices = try await Self.overfull(vault, id), phone = devices[2]
        try await Self.startOver(phone)
        for _ in 0..<4 { try await Self.round(devices, vault, days: 1) }
        #expect(try await phone.contents()["doc:a"]?.contains("iPhone") == true)
        try await phone.set("person:ada", "new", "3")
        try await phone.sync()
        try await phone.engine.writeSnapshot()
        for _ in 0..<4 { try await Self.round(devices, vault) }
        let new = try vault.device("New")
        await new.engine.limitHistories(edited: 1000)
        try await vault.pair(new, via: phone)
        for _ in 0..<4 { try await Self.round([new] + devices, vault, days: 1) }
        #expect(await new.engine.phase == .on)
        #expect(try await new.value("person:ada", "new") == "3")
    }

    /// The same after the recovery code. A new device can still join.
    @Test func recoveringKeepsWhatOthersLeftOut() async throws {
        let vault = TestVault(), id = entityID("doc:a"), phone = try await Self.overfull(vault, id)[2]
        try await phone.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true)
        #expect(try await phone.contents()["doc:a"]?.contains("iPhone") == true)
        for _ in 0..<4 { try await Self.round([phone], vault, days: 8) }
        let new = try vault.device("New")
        await new.engine.limitHistories(edited: 1000)
        try await vault.pair(new, via: phone)
        for _ in 0..<4 { try await Self.round([phone, new], vault, days: 4) }
        #expect(await new.engine.phase == .on)
        #expect(try await new.value("person:ada", "name") == "Ada")
    }

    /// The merged document would have too many bytes to be saved at all.
    @Test(arguments: [true, false]) func tooManyBytesStopNoStartingOver(isRecovery: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "iPhone"), id = entityID("doc:a"), phone = devices[2]
        for device in devices { await device.engine.limitDocuments(to: 10_000) }
        for device in devices {
            let name = device.name
            try await device.engine.edit(id) { try $0.put(obj: .ROOT, key: name, value: .Bytes(Data((0..<9000).map { _ in UInt8.random(in: 0...255) }))) }
        }
        for _ in 0..<4 { try await Self.round(devices, vault) }
        if isRecovery {
            try await phone.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true)
        } else {
            let backup = try await phone.backup()
            try await phone.set("person:ada", "z", "2")
            try await phone.sync()
            try await phone.restore(backup)
            await phone.engine.limitDocuments(to: 10_000)
            for _ in 0..<4 { try await Self.round([phone], vault, days: 1) }
        }
        #expect(try await phone.sync().tooLarge == [id])
        #expect(await phone.engine.phase == .on)
        #expect(try await phone.engine.read(id) { $0.keys(obj: .ROOT).contains("iPhone") } == true)
    }

    /// Changes name their keys one by one, and a document has them only once.
    /// So a document that fits can have changes that don't fit into a log.
    @Test func aSnapshotReplacesALogThatDoesntFit() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        for device in devices { await device.engine.limitBytes(edited: 3_000_000) }
        let keys = (0..<1000).map { "transactions/2026/\($0)/" + String(repeating: "k", count: 100) }
        for _ in 0..<20 {
            for isPut in [true, false] {
                try await mac.engine.edit(entityID("doc:a")) { document in
                    for key in keys { if isPut { try document.put(obj: .ROOT, key: key, value: .Int(1)) } else { try document.delete(obj: .ROOT, key: key) } }
                }
            }
        }
        try await mac.set("person:ada", "z", "2")
        try await mac.sync()
        #expect(try await phone.sync().rejected.count == 1)
        #expect(try await phone.value("person:ada", "z") == "2")
        #expect(try await phone.sync().rejected.isEmpty)
    }

    /// Random edits, deletions, backups and new devices. In the end no device is
    /// stuck, and nobody lost what wasn't deleted.
    @Test(arguments: first..<first + rounds) func overfullChaos(seed: Int) async throws {
        var random = Seeded(seed + 7000)
        let vault = TestVault()
        var devices = try await vault.devices("Mac", "iPad", "iPhone"), backups: [Int: URL] = [:]
        var added: [EntityID: Set<String>] = [:], restored: Set<Int> = [], hasLost = false
        func limit() async { for device in devices { await device.engine.limitHistories(edited: 300) } }
        await limit()
        let ids = ["a", "b", UUID().uuidString.lowercased(), UUID().uuidString.lowercased()].map { entityID("doc:" + $0) }
        for step in 0..<60 {
            let place = Int.random(in: 0..<devices.count, using: &random), device = devices[place], id = ids[Int.random(in: 0..<4, using: &random)]
            switch Int.random(in: 0..<20, using: &random) {
            case 0..<9:
                let key = "\(device.name)\(step)"
                do {
                    try await Self.add(device, id, key, Int.random(in: 1..<200, using: &random))
                    added[id, default: []].insert(key)
                } catch SyncError.tooLarge {} catch SyncError.deleted {}
            case 9..<15: try await device.sync()
            case 15:
                try await device.engine.delete(id)
                added[id] = []
            case 16: vault.clock.advance(days: Double.random(in: 0..<3, using: &random))
            case 17: backups[place] = try await device.backup()
            case 18:
                // Once only: a second one may be from before the new ID.
                guard let backup = backups[place], restored.insert(place).inserted else { continue }
                try await device.restore(backup)
                hasLost = true
            default:
                guard devices.count < 5 else { continue }
                let new = try vault.device("New\(devices.count)")
                try await devices[0].sync()
                await limit()
                // Before it reads anything, as every device has the same limit.
                await new.engine.limitHistories(edited: 300)
                try await vault.pair(new, via: devices[0])
                devices.append(new)
            }
            await limit()
        }
        var last: [SyncReport] = []
        func settle(_ rounds: Int) async throws {
            for _ in 0..<rounds {
                last = []
                for device in devices { last.append(try await device.sync()) }
                await limit()
                vault.clock.advance(days: 1.5)
            }
            for report in last { #expect(report.rejected.isEmpty && report.behind.isEmpty && !report.isWaiting, "\(report)") }
        }
        try await settle(20)
        for id in ids {
            var held: Set<String> = []
            for device in devices { held.formUnion(try await device.engine.read(id) { $0.keys(obj: .ROOT) } ?? []) }
            // A backup may lose edits that hadn't gone out.
            #expect(hasLost || added[id, default: []].isSubset(of: held), "\(id)")
        }
        let large = last.reduce(into: Set<EntityID>()) { $0.formUnion($1.tooLarge) }
        for device in devices { for id in large { try await device.engine.delete(id) } }
        try await settle(8)
        #expect(last.allSatisfy { $0.tooLarge.isEmpty })
        try await expectSame(devices, "\(large.count) too large")
    }
}

extension SyncEngine {
    /// Installs a replica that has nothing but this erased name.
    func installErased(_ id: EntityID) throws {
        let fresh = try freshReplica(state.device)
        try fresh.change { _ in try fresh.addErased([id.erasedName].compactMap(\.self), in: nil) }
        try install(fresh, keeping: .withNewBlobs) { _ in }
        discard(fresh)
    }

    func limitBytes(edited: Int) { (main.edited.bytes, main.merged.bytes) = (edited, 2 * edited) }
}
