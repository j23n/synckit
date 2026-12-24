import Foundation
import Testing
@testable import SyncKit

/// Everything at once: devices that edit, delete, attach files, join, turn
/// sync off and on, are removed, go back to a backup and stop anywhere, over a
/// store that shows each object late.
@Suite struct ChaosTests {
    /// More with `SYNCKIT_CHAOS=200 swift test --filter Chaos`.
    private static let rounds = ProcessInfo.processInfo.environment["SYNCKIT_CHAOS"].flatMap(Int.init) ?? 12

    private static let first = ProcessInfo.processInfo.environment["SYNCKIT_SEED"].flatMap(Int.init) ?? 0

    private final class Member {
        let device: TestDevice
        let store: LaggingStore
        /// The values this device wrote that others may not have yet.
        var unsent: Set<String> = []
        /// What the app shows: it reads again only what the engine reports as
        /// changed, and what it edited itself.
        var shown: [String: String] = [:]
        private var syncs = 0
        var backup: (folder: URL, unsent: Set<String>, shown: [String: String])?

        init(_ device: TestDevice, _ store: LaggingStore) { (self.device, self.store) = (device, store) }

        func show(_ ids: EntityID...) async throws { try await show(ids) }

        func show(_ ids: some Sequence<EntityID>) async throws {
            let living = Set(try await device.engine.entities())
            for id in ids { shown[id.description] = living.contains(id) ? try await device.engine.read(id) { render(.ROOT, .Map, $0) } : nil }
        }

        func sync() async throws -> SyncReport {
            let report = try await device.engine.sync()
            try await show(report.changed)
            // Now and then the app stops before it says so.
            syncs += 1
            if syncs % 4 > 0 { try await device.engine.handled(report) }
            return report
        }
    }

    @Test(arguments: first..<first + rounds) func nothingIsLost(seed: Int) async throws {
        var random = Seeded(seed + 100)
        let vault = TestVault()
        // The Mac adds and removes the others, and is never removed itself.
        let mac = try member("Mac", vault, &random)
        try await mac.device.engine.start(savedCode: vault.code)
        var members = [mac], sent: Set<String> = [], photos: [EntityID] = [], joined = 0

        func has(_ value: String) async throws -> Bool {
            let parts = value.split(separator: "/").map(String.init)
            return try await mac.device.value(parts[0], parts[1]) != nil
        }
        func sync(_ member: Member) async throws {
            // Several, so that it isn't only waiting.
            for _ in 0..<3 {
                let written = member.unsent
                do {
                    let report = try await member.sync()
                    #expect(report.rejected.allSatisfy { $0.hasPrefix("log/") }, "\(report.rejected)")
                    if try await member.device.engine.main.unsentIDs().isEmpty, try await member.device.engine.main.nextOutgoing() == nil {
                        sent.formUnion(written)
                        member.unsent.subtract(written)
                    }
                } catch SyncError.removed, SyncError.notSetUp, SyncError.notReady, ObjectStoreError.notFound {}
            }
        }
        func join(_ new: Member, via existing: Member) async throws {
            let code = PairingCode(app: testApp.id), offered = vault.clock.now
            try await new.device.engine.requestToJoin(with: code, keepingEdits: true)
            var approved = false
            for _ in 0..<100 {
                let progress = try await new.device.engine.continueJoining(with: code)
                if progress == .joined { return }
                if case .confirm = progress { try await new.device.engine.confirmJoining(with: code) }
                if !approved, let request = try await existing.device.engine.joinRequest(for: code, offeredAt: offered) {
                    do {
                        try await existing.device.engine.approve(request, for: code, offeredAt: offered)
                        approved = true
                    } catch ObjectStoreError.notFound, SyncError.notSetUp, SyncError.notReady {
                    } catch SyncError.removed, SyncError.codeExpired {
                        // Whoever it asked was removed meanwhile, or follows
                        // another keyring version now.
                        await new.device.engine.cancelJoining()
                        return
                    }
                }
            }
            // One that another change left out can't add anyone. Nor can one
            // that's starting over, and it may wait for a while for what the
            // store doesn't show.
            let state = await existing.device.engine.state
            guard !state.isLeftOut, state.replacing == nil else { return await new.device.engine.cancelJoining() }
            Issue.record("didn't join")
        }

        for step in 0..<90 {
            // Its backup was from before it took another ID.
            if await mac.device.engine.phase == .removed { return }
            let chosen = members.randomElement(using: &random)!, device = chosen.device
            let isEditing = await device.engine.phase == .on
            switch Int.random(in: 0..<20, using: &random) {
            case 0..<6 where isEditing:
                try await device.set("person:\(step % 3)", "v\(step)", "\(step)")
                try await chosen.show(entityID("person:\(step % 3)"))
                chosen.unsent.insert("person:\(step % 3)/v\(step)")
            case 6 where isEditing:
                let photo = EntityID.random(kind: "photo")!
                photos.append(photo)
                try await device.engine.attach(device.file(50 + step), to: photo, as: "original")
                try await chosen.show(photo)
            case 7 where isEditing:
                if let photo = photos.randomElement(using: &random) {
                    try await device.engine.delete(photo)
                    try await chosen.show(photo)
                }
            case 8 where members.count < 4:
                joined += 1
                let new = try member("Device \(joined)", vault, &random)
                try await new.device.set("person:0", "from\(joined)", "x")
                try await new.show(entityID("person:0"))
                new.unsent.insert("person:0/from\(joined)")
                let ready = await members.asyncFilter { await $0.device.engine.phase == .on }
                members.append(new)
                try await join(new, via: ready.randomElement(using: &random) ?? mac)
            case 9 where chosen !== mac && members.count > 2:
                do {
                    try await mac.device.engine.remove(await device.id)
                    members.removeAll { $0 === chosen }
                    // What the Mac hadn't read of it may be lost.
                    for value in Array(sent) where try await has(value) != true { sent.remove(value) }
                } catch SyncError.removed, ObjectStoreError.notFound, SyncError.notSetUp, SyncError.notReady {}
            case 10:
                chosen.backup = (try await device.backup(), chosen.unsent, chosen.shown)
            case 11:
                guard let backup = chosen.backup else { continue }
                chosen.backup = nil
                // A backup from before it joined isn't in the vault.
                try await device.restore(backup.folder)
                chosen.shown = backup.shown
                guard await device.engine.phase != .off else {
                    // It has another ID since, and the keys of the old one
                    // are gone.
                    chosen.unsent = backup.unsent
                    guard chosen !== mac else { return }
                    try await join(chosen, via: mac)
                    continue
                }
                chosen.unsent = backup.unsent
            case 12:
                chosen.store.stop(after: Int.random(in: 0..<6, using: &random))
                do { _ = try await chosen.sync() } catch {}
                chosen.store.stop(after: nil)
                try await device.restart()
            case 13: vault.clock.advance(days: 1.5)
            case 14 where chosen !== mac && isEditing:
                do { try await device.engine.turnOff() } catch SyncError.notReady { continue }
                try await device.set("person:1", "off\(step)", "\(step)")
                try await chosen.show(entityID("person:1"))
                chosen.unsent.insert("person:1/off\(step)")
                try await join(chosen, via: mac)
            default:
                try await sync(chosen)
                do { try await device.engine.uploadBlobs() } catch is SyncError {}
            }
        }
        for member in members { member.store.stopLagging() }
        do { _ = try await mac.sync() } catch SyncError.removed { return }
        // The last round in which the Mac was still starting over. It waits a
        // week for what the store lacks, and adds nobody meanwhile.
        var busy = 0
        for round in 0..<9 {
            if await mac.device.engine.state.replacing != nil { busy = round }
            for member in members {
                var isIn = true
                do { isIn = try await !member.sync().isLeftOut } catch SyncError.removed, SyncError.notSetUp { isIn = false }
                // The device that added it was removed itself, or doesn't
                // remember: the person adds it again.
                if !isIn, round >= 2 { try await join(member, via: mac) }
                #expect(isIn || round < max(3, busy + 2))
                if isIn { try await member.device.engine.uploadBlobs() }
            }
            if round == 3 {
                // IDs nobody has any more, such as from before a backup.
                var ids = Set<String>()
                for member in members {
                    let state = await member.device.engine.state
                    ids.formUnion([state.device, state.replacing?.id].compactMap { $0 })
                }
                for ghost in await mac.device.engine.devices().map(\.id) where !ids.contains(ghost) { try await mac.device.engine.remove(ghost) }
            }
            vault.clock.advance(days: round == 6 ? 31 : 1.5)
        }
        for member in members { sent.formUnion(member.unsent) }
        try await expectSame(members.map(\.device), "seed \(seed)")
        for value in sent {
            #expect(try await has(value), "seed \(seed) lost \(value)")
        }
        let referred = try await mac.device.engine.main.referencedBlobs()
        #expect(Set(vault.store.names("blob").map { $0.split(separator: "/").dropFirst(2).prefix(2).joined(separator: "/") })
            .isSubset(of: Set(referred.compactMap { BlobReference($0) }.map { "\($0.writer)/\($0.id)" })), "seed \(seed) left blobs")
        #expect(await mac.device.engine.devices().count == members.count)
        for member in members { #expect(try await member.sync().rejected.isEmpty, "seed \(seed)") }
        for member in members { #expect(try await member.device.contents() == member.shown, "seed \(seed)") }
    }

    private func member(_ name: String, _ vault: TestVault, _ random: inout Seeded) throws -> Member {
        let store = LaggingStore(vault.store, seed: Int.random(in: 1..<1_000_000, using: &random))
        return Member(try TestDevice(name, store, vault.clock), store)
    }
}

private extension Array {
    func asyncFilter(_ isIncluded: (Element) async -> Bool) async -> [Element] {
        var result: [Element] = []
        for element in self where await isIncluded(element) { result.append(element) }
        return result
    }
}
