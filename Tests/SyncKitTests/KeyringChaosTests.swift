import Crypto
import Foundation
import Testing
@testable import SyncKit

/// Random histories of the list of devices, on stores that show things late:
/// devices are added, removed and restored from backups, and one changes the
/// recovery code. `SYNCKIT_CHAOS` and `SYNCKIT_SEED` pick others.
@Suite struct KeyringChaosTests {
    private static let environment = ProcessInfo.processInfo.environment
    static let seeds: Range<Int> = {
        let first = environment["SYNCKIT_SEED"].flatMap(Int.init) ?? 1, count = environment["SYNCKIT_CHAOS"].flatMap(Int.init) ?? 0
        return first..<first + (count > 0 ? count : 4)
    }()

    /// The second device is lost, and nobody uses it again.
    @Test(arguments: seeds) func everyoneComesToRest(seed: Int) async throws {
        let history = try await History(seed)
        try await history.run()
        try await history.settle()
    }

    /// It's stolen instead. Once every device has seen its removal, whoever
    /// has its keys writes any version that it can sign.
    @Test(arguments: seeds) func aRemovedThiefStopsNobody(seed: Int) async throws {
        let history = try await History(seed)
        try await history.giveToThief()
        try await history.run()
        // Two sides may stay apart until someone enters the recovery code.
        try await history.settle(mayBeDisputed: true)
    }

    /// Any device removes any other. Those that removed each other stay apart,
    /// each side in order, until the person enters the code on one.
    @Test(arguments: seeds) func theCodeEndsAnyFight(seed: Int) async throws {
        let history = try await History(seed, isAnyoneRemoved: true)
        try await history.run()
        try await history.restOnEachSide()
        try await history.enterCode()
    }
}

private final class History {
    let seed: Int
    let vault = TestVault()
    private var random: Seeded
    private var stores: [LaggingStore] = [], devices: [TestDevice] = [], count = 0, trail: [String] = []
    private let lost: TestDevice, lostID: String, isAnyoneRemoved: Bool
    /// The keys of the lost device and of those it added.
    private var stolen: [String: PrivateKeys] = [:]

    init(_ seed: Int, isAnyoneRemoved: Bool = false) async throws {
        (self.seed, self.isAnyoneRemoved) = (seed, isAnyoneRemoved)
        random = Seeded(seed)
        var stores: [LaggingStore] = [], devices: [TestDevice] = []
        for number in 1...4 {
            let store = LaggingStore(vault.store, seed: seed * 100 + number), new = try TestDevice("D\(number)", store, vault.clock)
            stores.append(store)
            if let first = devices.first { try await Self.join(new, via: first, vault) } else { try await new.engine.start(savedCode: vault.code) }
            devices.append(new)
        }
        (self.stores, count) = (stores, 4)
        for _ in 0..<5 { for device in devices { _ = try? await device.sync() } }
        lost = devices[1]
        if !isAnyoneRemoved { devices.remove(at: 1) }
        lostID = await lost.id
        self.devices = devices
    }

    /// Fails like a person's attempt: they can try again later.
    private func attempt(_ what: String, _ body: () async throws -> Void) async throws {
        do {
            try await body()
            trail.append(what)
        } catch SyncError.removed, SyncError.notSetUp, SyncError.notReady, SyncError.keyringStalemate, SyncError.codeExpired, SyncError.wrongCode, ObjectStoreError.notFound {
            trail.append(what + " (failed)")
        }
    }

    /// Pairs on stores that show each message late.
    private static func join(_ new: TestDevice, via existing: TestDevice, _ vault: TestVault) async throws {
        let code = PairingCode(app: testApp.id), offered = vault.clock.now
        try await new.engine.requestToJoin(with: code, keepingEdits: true)
        var isApproved = false
        for _ in 0..<80 {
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

    func giveToThief() async throws {
        stolen[lostID] = await lost.engine.keys
        try await devices[0].engine.remove(lostID)
        for store in stores { store.stopLagging() }
        for _ in 0..<3 { for device in devices { try await device.sync() } }
    }

    /// Writes any version that a stolen key may sign.
    private func forge() throws {
        let objects = vault.store.all.filter { $0.key.hasPrefix("keys/") }
        let versions = objects.values.compactMap { try? Keyring.decode($0) }.sorted { ($0.version, $0.id.hex) < ($1.version, $1.id.hex) }
        guard let signer = stolen.keys.sorted().randomElement(using: &random), let keys = stolen[signer],
              let parent = versions.filter({ $0.payload.devices.contains { $0.id == signer } }).randomElement(using: &random),
              let ring = try? Keyring.open(parent, reader: signer, keys: keys) else { return }
        let kind = Int.random(in: 0..<5, using: &random), helper = try PrivateKeys.generate(enclave: false), others = ring.devices.map(\.id).filter { $0 != signer }
        let gone = kind == 0 ? others : kind == 1 ? others.filter { _ in Bool.random(using: &random) } : kind == 2 ? [signer] : []
        let adds = kind >= 2 || Bool.random(using: &random)
        let next = try ring.child(signer: signer, keys: keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256), mayBeInvalid: true) { payload, _ in
            for id in gone { SyncEngine.remove(id, 0, &payload) }
            if adds { payload.devices.append(.init(id: helper.id, keys: helper.publicKeys, addedAt: vault.clock.now)) }
        }
        if adds { stolen[helper.id] = helper }
        vault.store.all["keys/\(ring.vault)/\(next.version)/\(next.id.hex)"] = next.object
        trail.append("the thief writes \(next.version), removing \(gone.count)")
    }

    func run() async throws {
        var backups: [String: URL] = [:], isCodeChanged = isAnyoneRemoved, removals = 0
        for step in 0..<30 {
            if !stolen.isEmpty, Int.random(in: 0..<4, using: &random) == 0 { try forge() }
            guard let device = devices.randomElement(using: &random), await device.engine.phase == .on else { continue }
            switch Int.random(in: 0..<14, using: &random) {
            case 0..<3: try await device.set("person:\(step % 4)", "v\(step)", "1")
            case 3 where devices.count < 6:
                count += 1
                let store = LaggingStore(vault.store, seed: seed * 100 + count), new = try TestDevice("D\(count)", store, vault.clock)
                stores.append(store)
                try await attempt("\(device.name) adds \(new.name)") { try await Self.join(new, via: device, vault) }
                if await new.engine.phase == .off { await new.engine.cancelJoining() } else { devices.append(new) }
            case 4 where isAnyoneRemoved, 5 where isAnyoneRemoved:
                guard removals < 4, let other = await device.engine.devices().filter({ !$0.isThisDevice }).randomElement(using: &random) else { continue }
                removals += 1
                try await attempt("\(device.name) removes \(other.name)") { try await device.engine.remove(other.id) }
            case 4, 5: try await attempt("\(device.name) removes D2") { try await device.engine.remove(lostID) }
            case 6: backups[device.name] = try await device.backup()
            case 7:
                guard let backup = backups.removeValue(forKey: device.name) else { continue }
                try await device.restore(backup)
                trail.append("\(device.name) goes back")
            case 8 where !isCodeChanged && seed % 2 == 0:
                isCodeChanged = true
                try await attempt("\(device.name) changes the code") { try await device.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode()) }
            case 9: vault.clock.advance(days: 0.6)
            default: try await attempt("\(device.name) syncs") { try await device.sync() }
            }
        }
    }

    /// The person removes the lost device where they're asked and lets the
    /// others stay. Then everyone must follow one version, write no more of
    /// them, and hold the same.
    func settle(mayBeDisputed: Bool = false) async throws {
        for store in stores { store.stopLagging() }
        var problems: [String] = [], counts: [Int] = []
        for _ in 0..<14 {
            problems = []
            for device in devices {
                do {
                    var report = try await device.sync()
                    for id in report.heldFor {
                        if id == lostID || stolen[id] != nil { try await device.engine.remove(id) } else { try await device.engine.trust(id) }
                    }
                    if !report.heldFor.isEmpty { report = try await device.sync() }
                    if await device.engine.devices().contains(where: { $0.id == lostID }) { try await device.engine.remove(lostID) }
                    if report.isLeftOut { problems.append("\(device.name) is left out") }
                    if report.isKeyringDisputed, !mayBeDisputed { problems.append("\(device.name) is on a side") }
                    if report.isWaiting || !report.waitingFor.isEmpty { problems.append("\(device.name) waits") }
                    if !report.heldFor.isEmpty { problems.append("\(device.name) holds its edits") }
                } catch { problems.append("\(device.name): \(error)") }
            }
            counts.append(vault.store.names("keys").count)
            vault.clock.advance(days: 1.5)
        }
        var followed: Set<Data?> = [], contents: Set<[String: String]> = []
        for device in devices {
            followed.insert(await device.engine.keyring?.id)
            contents.insert(try await device.contents())
        }
        if followed.count > 1 { problems.append("\(followed.count) versions are followed") }
        if contents.count > 1 { problems.append("they hold different things") }
        if counts.suffix(5).first != counts.last { problems.append("new versions without end: \(counts)") }
        #expect(problems.isEmpty, "seed \(seed): \(problems) after: \(trail.joined(separator: "; "))")
    }
    /// Everyone stays, as far as the person is asked.
    func restOnEachSide() async throws {
        for store in stores { store.stopLagging() }
        var problems: [String] = [], counts: [Int] = []
        for _ in 0..<16 {
            var followed: [Data: Set<[String: String]>] = [:], isDisputed = false
            problems = []
            for device in devices {
                do {
                    var report = try await device.sync()
                    for id in report.heldFor { try await device.engine.trust(id) }
                    if !report.heldFor.isEmpty { report = try await device.sync() }
                    if report.isKeyringDisputed { isDisputed = true }
                    if report.isLeftOut { continue }
                    if let id = await device.engine.keyring?.id { followed[id, default: []].insert(try await device.contents()) }
                    if report.isWaiting || !report.waitingFor.isEmpty { problems.append("\(device.name) waits") }
                    if !report.heldFor.isEmpty { problems.append("\(device.name) holds its edits") }
                    // A removed device's last edits may have gone with the one
                    // that removed it (docs/FORMAT.md, "Known limits").
                    let current = Set(await device.engine.devices().map(\.id))
                    if !report.behind.isDisjoint(with: current) { problems.append("\(device.name) is behind") }
                } catch SyncError.removed {} catch { problems.append("\(device.name): \(error)") }
            }
            // Until the code, one may lack what a device on another side wrote
            // (docs/FORMAT.md, "Known limits").
            if isDisputed { problems = problems.filter { !$0.hasSuffix("is behind") && !$0.hasSuffix("waits") } } else {
                if followed.count > 1 { problems.append("\(followed.count) versions are followed") }
                if followed.values.contains(where: { $0.count > 1 }) { problems.append("they hold different things") }
            }
            counts.append(vault.store.names("keys").count)
            vault.clock.advance(days: 1.5)
        }
        if counts.suffix(5).first != counts.last { problems.append("new versions without end: \(counts)") }
        #expect(problems.isEmpty, "seed \(seed): \(problems) after: \(trail.joined(separator: "; "))")
    }

    /// The person enters the code on one that's still in, and keeps whom every
    /// side lists.
    func enterCode() async throws {
        var active: [TestDevice] = [], ids: Set<String> = [], problems: [String] = [], counts: [Int] = []
        for device in devices {
            guard await device.engine.phase == .on, await !device.engine.state.isLeftOut else { continue }
            active.append(device)
            ids.insert(await device.id)
        }
        guard let one = active.randomElement(using: &random) else { return }
        let sides = try await one.engine.keyringSides(with: vault.code), keeping = ids.intersection(sides[0].onEverySide).subtracting([await one.id])
        let mine = try await one.contents()
        var kept = [one]
        for device in active { if keeping.contains(await device.id) { kept.append(device) } }
        try await one.engine.recover(with: vault.code, keeping: keeping, keepingEdits: true, acceptingLosses: true)
        for _ in 0..<10 {
            problems = []
            for device in kept {
                let report = try await device.sync()
                for id in report.heldFor { try await device.engine.trust(id) }
                if report.isWaiting || !report.waitingFor.isEmpty || !report.heldFor.isEmpty { problems.append("\(device.name) waits") }
                if report.isKeyringDisputed { problems.append("\(device.name) is on a side") }
                if report.isLeftOut { problems.append("\(device.name) is left out") }
                // As above, a removed device's last edits may be gone.
                let current = Set(await device.engine.devices().map(\.id))
                if !report.behind.isDisjoint(with: current) { problems.append("\(device.name) is behind") }
            }
            counts.append(vault.store.names("keys").count)
            vault.clock.advance(days: 1.5)
        }
        if counts.suffix(5).first != counts.last { problems.append("new versions without end: \(counts)") }
        let now = try await one.contents()
        for device in kept where try await device.contents() != now { problems.append("\(device.name) holds something else") }
        for id in mine.keys where now[id] == nil { problems.append("\(id) is lost") }
        #expect(problems.isEmpty, "seed \(seed), \(one.name) enters the code: \(problems) after: \(trail.joined(separator: "; "))")
    }
}
