import Foundation
import Testing
@testable import SyncKit

/// Devices that all remove and add each other and change the recovery code at
/// once, over a store that shows each object late. Whatever comes of it, the
/// person can always end it with the code, and nothing anyone wrote is lost.
@Suite struct DisagreementTests {
    /// More with `SYNCKIT_CHAOS=200 swift test --filter Disagreement`.
    private static let rounds = ProcessInfo.processInfo.environment["SYNCKIT_CHAOS"].flatMap(Int.init) ?? 12
    private static let first = ProcessInfo.processInfo.environment["SYNCKIT_SEED"].flatMap(Int.init) ?? 0

    @Test(arguments: first..<first + rounds) func theCodeEndsEveryDisagreement(seed: Int) async throws {
        var random = Seeded(seed + 7)
        let vault = TestVault()
        var codes = [vault.code], written: [String] = [], stores: [LaggingStore] = []
        func device(_ name: String) throws -> TestDevice {
            let store = LaggingStore(vault.store, seed: Int.random(in: 1..<1_000_000, using: &random))
            stores.append(store)
            return try TestDevice(name, store, vault.clock)
        }
        /// What may go wrong while devices disagree.
        func attempt(_ body: () async throws -> Void) async throws {
            do { try await body() } catch SyncError.removed, SyncError.notSetUp, SyncError.notReady, SyncError.keyringStalemate, SyncError.codeExpired,
                SyncError.wrongCode, SyncError.notUploadedYet, ObjectStoreError.notFound {}
        }
        func join(_ new: TestDevice, via existing: TestDevice) async throws {
            let code = PairingCode(app: testApp.id), offered = vault.clock.now
            try await new.engine.requestToJoin(with: code, keepingEdits: true)
            var isApproved = false
            for _ in 0..<60 {
                let progress = try await new.engine.continueJoining(with: code)
                if progress == .joined { return }
                if case .confirm = progress { try await new.engine.confirmJoining(with: code) }
                if !isApproved, let request = try await existing.engine.joinRequest(for: code, offeredAt: offered) {
                    try await existing.engine.approve(request, for: code, offeredAt: offered)
                    isApproved = true
                }
            }
            throw SyncError.codeExpired
        }

        let first = try device("Device 0")
        try await first.engine.start(savedCode: vault.code)
        var devices = [first]
        for index in 1..<4 {
            let new = try device("Device \(index)")
            try await join(new, via: first)
            devices.append(new)
        }
        for _ in 0..<4 { for device in devices { try await attempt { try await device.sync() } } }

        for step in 0..<40 {
            let device = devices.randomElement(using: &random)!, other = devices.randomElement(using: &random)!
            guard await device.engine.phase == .on else { continue }
            switch Int.random(in: 0..<12, using: &random) {
            case 0..<4:
                try await device.set("person:\(step % 5)", "v\(step)", "\(step)")
                written.append("person:\(step % 5)/v\(step)")
            case 4:
                let photo = EntityID.random(kind: "photo")!
                try await device.engine.attach(device.file(50 + step), to: photo, as: "original")
            case 5..<7 where device !== other: try await attempt { try await device.engine.remove(await other.id) }
            case 7:
                let new = RecoveryCode()
                try await attempt {
                    try await device.engine.changeRecoveryCode(from: codes[codes.count - 1], to: new)
                    codes.append(new)
                }
            case 8: vault.clock.advance(days: 0.6)
            default:
                try await attempt { try await device.sync() }
                try await attempt { try await device.engine.uploadBlobs() }
            }
        }

        // The person picks a device, ends what's open there with the code, and
        // adds the others again where they need it.
        for store in stores { store.stopLagging() }
        var chosen: TestDevice?
        for device in devices where chosen == nil {
            if await device.engine.phase == .on { chosen = device }
        }
        let main = chosen ?? first
        func useCode() async throws {
            var isRecovered = false
            for code in codes.reversed() where !isRecovered {
                do {
                    try await main.engine.recover(with: code, keepingEdits: true, acceptingLosses: true)
                    isRecovered = true
                } catch SyncError.wrongCode {}
            }
            #expect(isRecovered, "seed \(seed)")
        }
        /// Everyone may stay, also those that someone removed.
        func sync(_ device: TestDevice) async throws -> SyncReport {
            let report = try await device.sync()
            for id in report.heldFor { try await device.engine.trust(id) }
            return report.heldFor.isEmpty ? report : try await device.sync()
        }
        /// Someone's removal of this device may come late. The code brings it
        /// back for good.
        func settleMain(isDone: Bool) async throws {
            do {
                if try await !sync(main).isKeyringDisputed || isDone { return }
            } catch SyncError.keyringStalemate, SyncError.removed {}
            try await useCode()
        }
        if chosen == nil { try await useCode() }
        for _ in 0..<2 { try await settleMain(isDone: false) }
        for round in 0..<12 {
            try await settleMain(isDone: true)
            for device in devices where device !== main {
                var isIn = false
                do { isIn = try await !sync(device).isLeftOut } catch SyncError.keyringStalemate, SyncError.removed {}
                if !isIn {
                    #expect(round < 8, "seed \(seed): \(device.name) isn't in")
                    try await attempt { try await join(device, via: main) }
                }
                try await attempt { try await device.engine.uploadBlobs() }
            }
            try await main.engine.uploadBlobs()
            vault.clock.advance(days: 1.2)
        }
        try await expectSame(devices, "seed \(seed)")
        for value in written {
            let parts = value.split(separator: "/").map(String.init)
            #expect(try await main.value(parts[0], parts[1]) != nil, "seed \(seed) lost \(value)")
        }
        for reference in try await main.engine.blobsElsewhere() { _ = try await main.engine.download(reference) }
        #expect(try await main.sync().isKeyringDisputed == false)
    }
}
