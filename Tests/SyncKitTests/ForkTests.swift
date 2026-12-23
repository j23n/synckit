import Crypto
import Foundation
import Testing
@testable import SyncKit

/// The rules for forks alone, on random histories: devices that see only some
/// of the versions change the keyring at once, and one of them may be stolen.
/// Signatures are left out, because checking them comes before.
@Suite struct ForkTests {
    private static func publicKeys(_ name: String) -> PublicKeys { PublicKeys(agreement: Data(name.utf8), mldsa: Data(), p256: Data()) }

    private struct Owner {
        var id: String
        var known: Set<Data>
        var current: Keyring.Checked
        /// Nobody listed it any more, or it saw a stalemate.
        var isOut = false
    }

    private struct World {
        var random: Seeded
        var versions: [Keyring.Checked] = []
        var owners: [Owner] = []
        var count = 0
        var usedCode = false
        var replacedCode = 0

        mutating func make(on parent: Keyring.Checked?, by signer: String, _ change: (inout Keyring.Payload) -> Void) -> Keyring.Checked {
            var payload = parent?.payload ?? Keyring.Payload(
                format: 1, app: "", vault: "", version: 0, parent: Data(), signer: "", createdAt: Date(timeIntervalSince1970: 0), devices: [], removed: [],
                recovery: publicKeys("code"), keyID: Data(), vaultKeys: [], earlier: [], details: Data())
            payload.version += 1
            payload.parent = parent?.id ?? Data()
            payload.signer = signer
            change(&payload)
            let version = Keyring.Checked(
                payload: payload, signed: .init(payload: Data("\(random.next())".utf8), signatures: .init(mldsa: Data(), p256: Data())), object: Data())
            versions.append(version)
            return version
        }

        mutating func newDevice() -> Keyring.Device {
            count += 1
            return .init(id: "device\(count)", keys: publicKeys("\(count)"), addedAt: Date(timeIntervalSince1970: 0))
        }

        static func remove(_ id: String, _ payload: inout Keyring.Payload) {
            guard let entry = payload.devices.first(where: { $0.id == id }) else { return }
            payload.devices.removeAll { $0.id == id }
            payload.removed.append(.init(id: id, keys: entry.keys, lastLog: 0))
        }

        /// One of the stolen devices writes any version it can sign.
        mutating func thiefActs(_ stolen: inout Set<String>) {
            let signer = stolen.sorted().randomElement(using: &random)!
            guard let parent = versions.filter({ $0.payload.devices.contains { $0.id == signer } }).randomElement(using: &random) else { return }
            let others = parent.payload.devices.map(\.id).filter { $0 != signer && Bool.random(using: &random) }
            let helper = newDevice(), adds = Bool.random(using: &random), takesNewID = Int.random(in: 0..<8, using: &random) == 0
            let removes = !takesNewID && Bool.random(using: &random)
            _ = make(on: parent, by: signer) { payload in
                if removes { for other in others { Self.remove(other, &payload) } }
                if adds || takesNewID { payload.devices.append(helper) }
                if takesNewID { Self.remove(signer, &payload) }
            }
            if adds || takesNewID { stolen.insert(helper.id) }
        }

        /// The versions this device knows, in order.
        func tree(_ owner: Owner?) -> KeyringTree {
            KeyringTree(versions.filter { owner?.known.contains($0.id) != false }.sorted { $0.version < $1.version }, acks: [:])
        }

        mutating func see(_ index: Int, all: Bool = false) {
            for version in versions where all || Int.random(in: 0..<4, using: &random) == 0 {
                var next: Keyring.Checked? = version
                while let current = next, owners[index].known.insert(current.id).inserted { next = versions.first { $0.id == current.payload.parent } }
            }
            guard case .follow(let choice)? = tree(owners[index]).outcome(following: owners[index].current.id) else { return owners[index].isOut = true }
            owners[index].isOut = !choice.version.payload.devices.contains { $0.id == owners[index].id }
            if !owners[index].isOut { owners[index].current = choice.version }
        }
    }

    /// - Parameter thief: whether the second device is stolen and writes
    ///   whatever it likes, wherever it still may, and so do those it adds.
    ///   Returns all of these.
    private static func history(_ seed: UInt64, thief: Bool, code: Bool) -> (world: World, stolen: Set<String>) {
        var world = World(random: Seeded(Int(seed)))
        let devices = (0..<4).map { _ in world.newDevice() }
        let first = world.make(on: nil, by: devices[0].id) { $0.devices = devices }
        world.owners = devices.map { Owner(id: $0.id, known: [first.id], current: first) }
        var stolen: Set<String> = thief ? [devices[1].id] : []
        for _ in 0..<Int.random(in: 4..<30, using: &world.random) {
            let index = Int.random(in: 0..<world.owners.count, using: &world.random)
            if stolen.contains(world.owners[index].id) {
                world.thiefActs(&stolen)
                continue
            }
            if Bool.random(using: &world.random) { world.see(index) }
            let owner = world.owners[index]
            guard !owner.isOut else { continue }
            let kind = Int.random(in: 0..<10, using: &world.random)
            let version: Keyring.Checked
            if kind < 4 {
                let added = world.newDevice()
                version = world.make(on: owner.current, by: owner.id) { $0.devices.append(added) }
                world.owners.append(Owner(id: added.id, known: owner.known.union([version.id]), current: version))
            } else if kind < 7 || !code {
                guard let other = owner.current.payload.devices.map(\.id).filter({ $0 != owner.id }).randomElement(using: &world.random) else { continue }
                version = world.make(on: owner.current, by: owner.id) { World.remove(other, &$0) }
            } else if kind < 8 {
                let replaces = Bool.random(using: &world.random)
                world.usedCode = true
                if replaces { world.replacedCode += 1 }
                let key = publicKeys("code\(world.replacedCode)")
                version = world.make(on: owner.current, by: Keyring.recoveryID) { if replaces { $0.recovery = key } }
            } else { continue }
            world.owners[index].known.insert(version.id)
            world.owners[index].current = version
        }
        return (world, stolen)
    }

    /// `FORK_SEEDS=0..<3000` tries more.
    private static let seeds: Range<UInt64> = {
        let bounds = ProcessInfo.processInfo.environment["FORK_SEEDS"]?.components(separatedBy: "..<").compactMap(UInt64.init) ?? []
        return bounds.count == 2 ? bounds[0]..<bounds[1] : 0..<200
    }()

    @Test func everyoneComesToTheSameVersionUnlessDevicesRemovedEachOther() throws {
        var settled = 0
        for seed in Self.seeds {
            var (world, _) = Self.history(seed, thief: seed % 2 == 0, code: seed % 3 == 0)
            var together: Set<Data> = []
            for index in world.owners.indices {
                for _ in 0..<Int(seed % 3) { world.see(index) }
                let before = world.owners[index].current
                world.see(index, all: true)
                guard case .follow(let choice)? = world.tree(nil).outcome(following: before.id) else { continue }
                if !choice.isDisputed { together.insert(choice.version.id) }
            }
            if case .follow(let choice)? = world.tree(nil).outcome() {
                #expect(!choice.isDisputed, "seed \(seed)")
                together.insert(choice.version.id)
                settled += 1
                #expect(world.tree(nil).sides().map(\.id) == [choice.version.id], "seed \(seed)")
            } else {
                #expect(world.tree(nil).sides().count > 0, "seed \(seed)")
            }
            #expect(together.count <= 1, "seed \(seed)")
        }
        #expect(settled > Self.seeds.count / 4)
    }

    /// A device that follows a version and looks again comes to rest, and all
    /// that aren't disputed rest at the same one.
    @Test func nobodyGoesBackAndForth() throws {
        for seed in Self.seeds {
            let (world, _) = Self.history(seed, thief: seed % 2 == 0, code: seed % 3 == 0), tree = world.tree(nil)
            var together: Set<Data> = []
            for owner in world.owners where !owner.isOut {
                var current = owner.current.id, isAtRest = false, choice: KeyringTree.Choice?
                for _ in 0..<4 where !isAtRest {
                    guard case .follow(let next)? = tree.outcome(following: current), next.version.payload.devices.contains(where: { $0.id == owner.id }) else {
                        choice = nil
                        break
                    }
                    isAtRest = next.version.id == current
                    (current, choice) = (next.version.id, next)
                }
                guard let choice else { continue }
                #expect(isAtRest, "seed \(seed)")
                if !choice.isDisputed { together.insert(current) }
            }
            #expect(together.count <= 1, "seed \(seed)")
        }
    }

    /// Whoever saw the stolen device removed never follows a version that has
    /// it, whatever it and the devices it adds write, or sends nothing until
    /// it's removed there too or the person has decided.
    @Test func aStolenDeviceNeverComesBack() throws {
        var removals = 0
        for seed in Self.seeds {
            let (world, stolen) = Self.history(seed, thief: true, code: false)
            let thief = "device2"
            for index in world.owners.indices where !stolen.contains(world.owners[index].id) && !world.owners[index].isOut {
                let before = world.owners[index].current
                guard before.payload.removed.contains(where: { $0.id == thief }) else { continue }
                // It may also have taken a new ID, which nobody holds against
                // it.
                let tree = world.tree(nil), lineage = tree.lineage(of: before.id)
                guard !world.versions.contains(where: { version in
                    lineage.contains(version.id) && version.payload.signer == thief && version.payload.removed.contains { $0.id == thief }
                }) else { continue }
                // It may have to wait for the code, but goes nowhere else.
                guard case .follow(let choice)? = world.tree(nil).outcome(following: before.id) else { continue }
                removals += 1
                let isListed = choice.version.payload.devices.contains { $0.id == thief }
                let doubted = choice.doubted(by: world.owners[index].id)
                #expect(!isListed || doubted.contains(thief), "seed \(seed)")
                // Nor do the devices it adds, unless one was left in the vault.
                let left = Set(before.payload.devices.map(\.id)), listed = Set(choice.version.payload.devices.map(\.id))
                if left.isDisjoint(with: stolen) { #expect(listed.intersection(stolen).isSubset(of: doubted), "seed \(seed)") }
            }
        }
        #expect(removals > Self.seeds.count / 6)
    }

    /// Using the code settles everything for the side it's used on.
    @Test func theCodeSettlesIt() throws {
        for seed in Self.seeds {
            var (world, stolen) = Self.history(seed, thief: seed % 2 == 0, code: false)
            guard let owner = world.owners.first(where: { !stolen.contains($0.id) && !$0.isOut }),
                  case .follow(let mine)? = world.tree(nil).outcome(following: owner.current.id) else { continue }
            let replaces = Bool.random(using: &world.random)
            let used = world.make(on: mine.version, by: Keyring.recoveryID) { if replaces { $0.recovery = Self.publicKeys("new") } }
            let tree = world.tree(nil)
            for following in [nil] + world.versions.map({ Optional($0.id) }) {
                guard case .follow(let choice)? = tree.outcome(following: following) else {
                    Issue.record("seed \(seed)")
                    continue
                }
                #expect(choice.version.id == used.id && !choice.isDisputed, "seed \(seed)")
            }
        }
    }

    // MARK: What happens afterwards

    private struct Change { var removed: [String], added: Keyring.Device?, version: Data }

    /// Honest devices add devices, remove only what's stolen and change the
    /// code, seeing only some versions, while the thief writes what it likes.
    /// Then everyone sees everything, makes again what lost, and the person
    /// removes the stolen devices wherever they're listed. All come to rest
    /// together, without the thief.
    @Test func everyoneComesToRestWithoutTheThief() throws {
        for seed in Self.seeds {
            var world = World(random: Seeded(Int(seed) + 77))
            let start = (0..<4).map { _ in world.newDevice() }, first = world.make(on: nil, by: start[0].id) { $0.devices = start }
            world.owners = start.map { Owner(id: $0.id, known: [first.id], current: first) }
            var stolen: Set<String> = [start[1].id], pending: [String: [Change]] = [:], isCodeChanged = false
            func write(_ index: Int, removing: [String] = [], adding: Keyring.Device? = nil) {
                let owner = world.owners[index], now = owner.current.payload
                let gone = removing.filter { id in now.devices.contains { $0.id == id } }
                let new = adding.flatMap { device in (now.devices.map(\.id) + now.removed.map(\.id)).contains(device.id) ? nil : device }
                guard !gone.isEmpty || new != nil else { return }
                let version = world.make(on: owner.current, by: owner.id) { payload in
                    for id in gone { World.remove(id, &payload) }
                    if let new { payload.devices.append(new) }
                }
                world.owners[index].known.insert(version.id)
                world.owners[index].current = version
                pending[owner.id, default: []].append(Change(removed: gone, added: new, version: version.id))
            }
            for _ in 0..<Int.random(in: 4..<25, using: &world.random) {
                let index = Int.random(in: 0..<world.owners.count, using: &world.random)
                if stolen.contains(world.owners[index].id) {
                    world.thiefActs(&stolen)
                    continue
                }
                if Bool.random(using: &world.random) { world.see(index) }
                guard !world.owners[index].isOut else { continue }
                let current = world.owners[index].current
                switch Int.random(in: 0..<10, using: &world.random) {
                case 0..<3:
                    let new = world.newDevice()
                    write(index, adding: new)
                    world.owners.append(Owner(id: new.id, known: world.owners[index].known, current: world.owners[index].current))
                case 3..<6:
                    if let target = current.payload.devices.map(\.id).filter(stolen.contains).randomElement(using: &world.random) { write(index, removing: [target]) }
                case 6 where seed % 3 == 0 && !isCodeChanged:
                    isCodeChanged = true
                    let version = world.make(on: current, by: Keyring.recoveryID) { $0.recovery = Self.publicKeys("new") }
                    world.owners[index].known.insert(version.id)
                    world.owners[index].current = version
                default: break
                }
            }
            var isAtRest = false
            for round in 0..<25 where !isAtRest {
                if round < 3 { world.thiefActs(&stolen) }
                let before = world.versions.count
                for index in world.owners.indices where !stolen.contains(world.owners[index].id) {
                    let owner = world.owners[index], tree = world.tree(nil)
                    guard case .follow(let choice)? = tree.outcome(following: owner.current.id), choice.version.payload.devices.contains(where: { $0.id == owner.id }) else {
                        world.owners[index].isOut = true
                        continue
                    }
                    world.owners[index].isOut = false
                    world.owners[index].current = choice.version
                    write(index, removing: choice.lostRemovals.map(\.device.id).filter { $0 != owner.id })
                    let lineage = tree.lineage(of: choice.version.id)
                    for change in pending[owner.id] ?? [] where !lineage.contains(change.version) && tree.version(change.version) != nil {
                        pending[owner.id]?.removeAll { $0.version == change.version }
                        if !change.removed.isEmpty, choice.overruled.contains(change.version) { continue }
                        if let added = change.added, tree.isRemoved(added.id) { continue }
                        write(index, removing: change.removed, adding: change.added)
                    }
                    if world.owners[index].current.id == choice.version.id, let lost = choice.lostAdditions.first { write(index, adding: lost.device) }
                    for id in world.owners[index].current.payload.devices.map(\.id).filter(stolen.contains) { write(index, removing: [id]) }
                }
                isAtRest = world.versions.count == before
            }
            #expect(isAtRest, "seed \(seed)")
            let tree = world.tree(nil), inside = world.owners.filter { !stolen.contains($0.id) && !$0.isOut }
            let isDisputed = inside.map { owner in if case .follow(let choice)? = tree.outcome(following: owner.current.id) { choice.isDisputed } else { false } }
            #expect(Set(inside.map(\.current.id)).count <= 1 || isDisputed.allSatisfy { $0 }, "seed \(seed)")
            #expect(inside.allSatisfy { $0.current.payload.devices.allSatisfy { !stolen.contains($0.id) } }, "seed \(seed)")
        }
    }

    // MARK: Single cases

    /// A thief writes thousands of versions that change nothing on top of one
    /// that a device still keeps as pending.
    @Test func aLongChainCrashesNobody() async throws {
        var payload = Keyring.Payload(format: 1, app: "", vault: "", version: 0, parent: Data(), signer: "a", createdAt: Date(timeIntervalSince1970: 0),
                                      devices: ["a", "b", "c"].map { .init(id: $0, keys: Self.publicKeys($0), addedAt: Date(timeIntervalSince1970: 0)) }, removed: [],
                                      recovery: Self.publicKeys("code"), keyID: Data(), vaultKeys: [], earlier: [], details: Data())
        var versions: [Keyring.Checked] = []
        for number in 1...3000 {
            payload.version = number
            payload.parent = versions.last?.id ?? Data()
            versions.append(.init(payload: payload, signed: .init(payload: Data("\(number)".utf8), signatures: .init(mldsa: Data(), p256: Data())), object: Data()))
        }
        let tree = KeyringTree(versions, acks: [:]), first = versions[0].id
        // The size of the stack of the threads that run actors on Apple's platforms.
        await withCheckedContinuation { done in
            let thread = Thread { _ = tree.isSettled(first, in: [first]); done.resume() }
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }

    /// A version without signatures, with an ID before `other`'s if given.
    private func make(on parent: Keyring.Checked?, by signer: String, before other: Keyring.Checked? = nil, adding: [String] = [], removing: [String] = [], newKey: Bool = false) -> Keyring.Checked {
        var payload = parent?.payload ?? Keyring.Payload(format: 1, app: "", vault: "", version: 0, parent: Data(), signer: signer, createdAt: Date(timeIntervalSince1970: 0),
                                                         devices: [], removed: [], recovery: Self.publicKeys("code"), keyID: Data(), vaultKeys: [], earlier: [], details: Data())
        payload.version += 1
        payload.parent = parent?.id ?? Data()
        payload.signer = signer
        for id in removing { SyncEngine.remove(id, 0, &payload) }
        if parent == nil || !removing.isEmpty || newKey { payload.keyID = Data(UUID().uuidString.utf8) }
        payload.devices += adding.map { .init(id: $0, keys: Self.publicKeys($0), addedAt: Date(timeIntervalSince1970: 0)) }
        while true {
            let version = Keyring.Checked(payload: payload, signed: .init(payload: Data(UUID().uuidString.utf8), signatures: .init(mldsa: Data(), p256: Data())), object: Data())
            if let other, version.id.hex > other.id.hex { continue }
            return version
        }
    }

    /// The Mac added the iPhone, the iPad removed that, and the Mac the iPad.
    /// Another version wins. The iPhone was removed, so nobody adds it again.
    @Test func whatWasRemovedIsntAddedAgain() throws {
        let first = make(on: nil, by: "studio", adding: ["studio", "mac", "ipad"]), add = make(on: first, by: "mac", adding: ["iphone"])
        let removal = make(on: add, by: "ipad", removing: ["iphone"]), out = make(on: removal, by: "mac", removing: ["ipad"])
        let winner = make(on: first, by: "studio", before: add, adding: ["new"]), again = make(on: winner, by: "mac", removing: ["ipad"])
        let tree = KeyringTree([first, add, winner, removal, again, out], acks: [:])
        guard case .follow(let choice)? = tree.outcome(following: again.id) else { Issue.record("stalemate"); return }
        #expect(choice.version.id == again.id)
        #expect(choice.lostAdditions.map(\.device.id) == [])
    }

    /// The Mac adds the iPhone, and the iPad removes it. The Studio's version,
    /// which has neither, wins and uses the key that the iPhone has. Later the
    /// Mac's side wins after all.
    @Test func aRemovedDevicesKeyIsReplaced() throws {
        let first = make(on: nil, by: "studio", adding: ["studio", "mac", "ipad"]), add = make(on: first, by: "mac", adding: ["iphone"])
        let removal = make(on: add, by: "ipad", removing: ["iphone"]), other = make(on: first, by: "studio", adding: ["new"])
        #expect(!KeyringTree([first, add, other], acks: [:]).isKeyLeaked(of: other))
        let tree = KeyringTree([first, add, other, removal], acks: [:])
        #expect(tree.isKeyLeaked(of: other))
        #expect(!tree.isKeyLeaked(of: removal))
        let changed = make(on: other, by: "mac", newKey: true)
        #expect(!KeyringTree([first, add, other, removal, changed], acks: [:]).isKeyLeaked(of: changed))
        // What the iPhone says itself doesn't count.
        var claim = make(on: add, by: "iphone")
        claim.payload.keyID = changed.payload.keyID
        #expect(!KeyringTree([first, add, other, removal, changed, claim], acks: [:]).isKeyLeaked(of: changed))

        // Someone changes the code on the Mac's side, which wins that way.
        var code = make(on: add, by: Keyring.recoveryID, newKey: true)
        code.payload.recovery = Self.publicKeys("new code")
        guard case .follow(let choice)? = KeyringTree([first, add, other, removal, changed, code], acks: [:]).outcome(following: code.id) else {
            Issue.record("stalemate")
            return
        }
        #expect(choice.version.id == code.id)
        #expect(choice.withheld(for: "mac")[changed.payload.keyID]?.contains("iphone") == true)
    }

    /// The iPhone's version removes everyone else and is void.
    @Test func aVoidVersionSettlesNothing() throws {
        let first = make(on: nil, by: "mac", adding: ["mac", "iphone", "ipad"]), change = make(on: first, by: "mac", adding: ["new"])
        let removal = make(on: change, by: "mac", removing: ["iphone"]), forged = make(on: change, by: "iphone", removing: ["mac", "ipad", "new"])
        for versions in [[first, change, removal], [first, change, removal, forged]] {
            let tree = KeyringTree(versions, acks: [:])
            #expect(!tree.isSettled(change.id, in: tree.lineage(of: removal.id)))
        }
    }
}
