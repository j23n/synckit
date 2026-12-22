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
                guard let signer = stolen.sorted().randomElement(using: &world.random) else { continue }
                let possible = world.versions.filter { version in version.payload.devices.contains { $0.id == signer } }
                guard let parent = possible.randomElement(using: &world.random) else { continue }
                let others = parent.payload.devices.map(\.id).filter { $0 != signer && Bool.random(using: &world.random) }
                let helper = world.newDevice(), adds = Bool.random(using: &world.random), removes = Bool.random(using: &world.random)
                _ = world.make(on: parent, by: signer) { payload in
                    if removes { for other in others { World.remove(other, &payload) } }
                    if adds { payload.devices.append(helper) }
                }
                if adds { stolen.insert(helper.id) }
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
}
