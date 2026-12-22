import Crypto
import Foundation

/// Every valid version of one vault's keyring, and the rules by which devices
/// follow the same one (docs/FORMAT.md, "Forks").
///
/// A removal voids what the removed device signed next to it or later. Where
/// two devices removed each other, another device or the recovery code decides,
/// and until then each device stays where it is.
struct KeyringTree {
    /// Version 1 first, and parents before children.
    let versions: [Keyring.Checked]
    private let byID: [Data: Keyring.Checked]
    private let children: [Data: [Keyring.Checked]]
    /// Whom each version removes, and who signed it.
    private let removed: [Data: Set<String>]
    private let signers: [Data: String]
    /// The versions that void each one, unless they're void themselves.
    private let voiding: [Data: [Data]]
    private let below: [Data: Side]

    /// What a version and all that descend from it say together.
    private struct Side {
        /// How often each recovery key signed.
        var recoverySignatures: [String: Int] = [:]
        var replacedRecovery: Set<String> = []
        /// The devices that acknowledged or signed one of them.
        var followers: Set<String> = []

        mutating func add(_ other: Side) {
            recoverySignatures.merge(other.recoverySignatures, uniquingKeysWith: +)
            replacedRecovery.formUnion(other.replacedRecovery)
            followers.formUnion(other.followers)
        }
    }

    /// - Parameter acks: by device, the IDs (hex) of the versions it followed.
    ///   Each checked against the keys in that version.
    init(_ versions: [Keyring.Checked], acks: [String: Set<String>]) {
        var seen: Set<Data> = []
        let versions = versions.filter { seen.insert($0.id).inserted }
        self.versions = versions
        let byID = Dictionary(versions.map { ($0.id, $0) }) { first, _ in first }
        self.byID = byID
        children = Dictionary(grouping: versions.dropFirst()) { $0.payload.parent }

        var removed: [Data: Set<String>] = [:], signers: [Data: String] = [:], removers: [String: [Keyring.Checked]] = [:]
        for version in versions {
            guard let parent = byID[version.payload.parent] else { continue }
            signers[version.id] = version.payload.signer == Keyring.recoveryID ? Self.name(of: parent.payload.recovery) : version.payload.signer
            let gone = Self.removed(by: version, parent: parent)
            removed[version.id] = gone
            for name in gone { removers[name, default: []].append(version) }
        }
        (self.removed, self.signers) = (removed, signers)
        voiding = Dictionary(uniqueKeysWithValues: versions.map { version in
            (version.id, (signers[version.id].flatMap { removers[$0] } ?? []).filter { !Self.descends($0, from: version, byID) }.map(\.id))
        })

        var followers: [String: Set<String>] = [:]
        for (device, ids) in acks { for id in ids { followers[id, default: []].insert(device) } }
        var sides: [Data: Side] = [:]
        for version in versions.reversed() {
            var own = Side(followers: followers[version.id.hex] ?? [])
            own.followers.insert(version.payload.signer)
            if let parent = byID[version.payload.parent] {
                let recovery = Self.name(of: parent.payload.recovery)
                if signers[version.id] == recovery { own.recoverySignatures[recovery] = 1 }
                if version.payload.recovery != parent.payload.recovery { own.replacedRecovery.insert(recovery) }
            }
            sides[version.id, default: Side()].add(own)
            if let side = sides[version.id], byID[version.payload.parent] != nil { sides[version.payload.parent, default: Side()].add(side) }
        }
        below = sides
    }

    private static func descends(_ version: Keyring.Checked, from ancestor: Keyring.Checked, _ byID: [Data: Keyring.Checked]) -> Bool {
        var next: Keyring.Checked? = version
        while let current = next, current.version > ancestor.version { next = byID[current.payload.parent] }
        return next?.id == ancestor.id
    }

    /// What a recovery key is called among signers.
    private static func name(of recovery: PublicKeys) -> String {
        "recovery/" + Data(SHA256.hash(data: recovery.agreement + recovery.mldsa + recovery.p256)).hex
    }

    /// The devices a version removes, but not one that removes itself, as
    /// when it takes a new ID, and the recovery key it replaces.
    private static func removed(by version: Keyring.Checked, parent: Keyring.Checked) -> Set<String> {
        var result = Set(version.payload.removed.map(\.id)).subtracting(parent.payload.removed.map(\.id))
        result.remove(version.payload.signer)
        if version.payload.recovery != parent.payload.recovery { result.insert(name(of: parent.payload.recovery)) }
        return result
    }

    // MARK: Which versions count

    private enum Standing {
        /// Nothing that counts voids it.
        case counts
        case void
        /// Devices removed each other.
        case open
    }

    /// Works out which of `alive` count, taking `accepted` for granted. A
    /// version is void when its parent is, or when one that counts removed its
    /// signer without descending from it. What this can't settle, because
    /// removals go round in a circle, stays open.
    private func standings(_ alive: Set<Data>, accepting accepted: Set<Data>) -> [Data: Standing] {
        var result: [Data: Standing] = [:]
        for id in accepted { result[id] = .counts }
        var isChanging = true
        while isChanging {
            isChanging = false
            for version in versions where result[version.id] == nil && alive.contains(version.id) {
                let parent = result[version.payload.parent], against = (voiding[version.id] ?? []).filter(alive.contains)
                if parent == .void || against.contains(where: { result[$0] == .counts }) {
                    result[version.id] = .void
                } else if parent == .counts, against.allSatisfy({ result[$0] == .void }) {
                    result[version.id] = .counts
                } else { continue }
                isChanging = true
            }
        }
        for id in alive where result[id] == nil { result[id] = .open }
        return result
    }

    // MARK: Which one to follow

    struct Choice {
        var version: Keyring.Checked
        /// Whether devices removed each other, so that others may follow
        /// another version.
        var isDisputed: Bool
        /// The changes that `version` lacks and that must be made again.
        fileprivate(set) var lostRemovals: [LostRemoval] = []
        fileprivate(set) var lostAdditions: [LostAddition] = []
        /// The versions that a use of the recovery code overruled for good. Not
        /// those that a mere change of the code did, while nothing else spoke
        /// against them: their changes must be made again.
        fileprivate(set) var overruled: Set<Data> = []
        /// The removals in versions that aren't followed, whether they count
        /// or not, unless someone recovered the vault since.
        fileprivate(set) var doubts: [Doubt] = []
        /// By the key ID of a version that isn't followed, whom it or one it
        /// descends from removed: they mustn't get that key.
        fileprivate(set) var withheld: [Data: Set<String>] = [:]
        /// The versions that changed the recovery code on other sides, as long
        /// as a device may still be there.
        fileprivate(set) var rivals: [Data] = []

        /// Devices that `version` lists though someone removed them. Nobody
        /// but the person can tell whether they're stolen.
        func doubted(by device: String) -> Set<String> {
            let listed = Set(version.payload.devices.map(\.id))
            return doubts.reduce(into: Set<String>()) { result, doubt in
                // A device that is out, and that removed this one too, says
                // nothing that this one should listen to.
                if doubt.removed.contains(device), doubt.signer != Keyring.recoveryID, !listed.contains(doubt.signer) { return }
                result.formUnion(doubt.removed.union(doubt.heirs).intersection(listed))
            }.subtracting([device])
        }
    }

    struct Doubt {
        var signer: String
        var removed: Set<String>
        /// The devices that those added since, on the way to the followed
        /// version, and that these added. One of them may be the same device
        /// under a new ID.
        var heirs: Set<String>
    }

    struct LostRemoval {
        var device: Keyring.Removed
        /// Whether this device followed it.
        var wasFollowed: Bool
        /// Whether nothing speaks against it.
        var counts: Bool
        var at: Date
    }

    struct LostAddition {
        var device: Keyring.Device
        /// The version that added it.
        var version: Keyring.Checked
    }

    enum Outcome {
        case follow(Choice)
        /// The devices that signed these children of one version removed each
        /// other, or changed the recovery code at once.
        case stalemate([Keyring.Checked])
    }

    /// Goes from version 1 to the version to follow.
    ///
    /// - Parameter current: the ID of the version this device follows, if it
    ///   follows one.
    /// - Parameter mayStay: whether such a device stays at a version when all
    ///   that build on it are by devices that removed each other.
    func outcome(following current: Data? = nil, mayStay: Bool = true) -> Outcome? {
        guard var version = versions.first else { return nil }
        let mine = current.map(lineage) ?? []
        var alive = Set(versions.map(\.id)), path: Set<Data> = [version.id], overruled: Set<Data> = [], isDisputed = false
        /// Where the recovery code was changed on several sides: the parent,
        /// the side followed and the others.
        var codeForks: [(parent: Keyring.Checked, own: Keyring.Checked, rivals: [Data])] = []
        /// Overruled versions that would count without the code, or that only
        /// the code could settle, with the number of the version where the
        /// sides part.
        var unopposed: [Data: Int] = [:], undecided: [Data: Int] = [:]
        // `plain` is what everyone with these versions works out. A device
        // also takes for granted what it already followed, up to the first
        // version that is void for everyone.
        var plain: [Data: Standing] = [:], standing: [Data: Standing] = [:]
        func judge() {
            plain = standings(alive, accepting: path)
            let own = versions.filter { mine.contains($0.id) && alive.contains($0.id) }.prefix { plain[$0.id] != .void }.map(\.id)
            standing = standings(alive, accepting: path.union(own))
        }
        judge()
        while true {
            let siblings = (children[version.id] ?? []).filter { alive.contains($0.id) }
            let recovery = Self.name(of: version.payload.recovery)
            let recovered = siblings.filter { below[$0.id]?.recoverySignatures[recovery] != nil }
            if !recovered.isEmpty {
                // The recovery code goes before everything.
                let replaced = recovered.filter { below[$0.id]?.replacedRecovery.contains(recovery) == true }
                let winner: Keyring.Checked
                if replaced.count > 1 {
                    guard let own = replaced.first(where: { mine.contains($0.id) }) else { return .stalemate(replaced) }
                    codeForks.append((version, own, replaced.map(\.id).filter { $0 != own.id }))
                    winner = own
                } else {
                    func uses(_ side: Keyring.Checked) -> Int { below[side.id]?.recoverySignatures[recovery] ?? 0 }
                    guard let best = replaced.first ?? recovered.min(by: { (uses($1), $0.id.hex) < (uses($0), $1.id.hex) }) else { return nil }
                    winner = best
                }
                for other in siblings where other.id != winner.id {
                    let gone = descendants(of: other)
                    overruled.formUnion(gone)
                    for id in gone where alive.contains(id) {
                        if plain[id] == .counts { unopposed[id] = version.version } else if plain[id] == .open { undecided[id] = version.version }
                    }
                }
                version = winner
                path.insert(version.id)
                if siblings.count > 1 || standing[version.id] != .counts || plain[version.id] != .counts {
                    alive.subtract(overruled)
                    judge()
                }
                continue
            }
            let possible = siblings.filter { standing[$0.id] != .void }
            guard !possible.isEmpty else { break }
            // One that counts goes before those of devices that removed each
            // other, so that a fight between two holds up nobody else.
            guard let best = possible.filter({ standing[$0.id] == .counts }).min(by: { $0.id.hex < $1.id.hex }) else {
                // A device of the vault goes no further than what counts, and
                // the person decides about those that removed each other.
                guard mayStay, current != nil else { return .stalemate(possible) }
                isDisputed = true
                break
            }
            version = best
            if plain[version.id] != .counts { isDisputed = true }
            path.insert(version.id)
        }
        var choice = Choice(version: version, isDisputed: isDisputed)
        for fork in codeForks where isOpen(fork.own, next: fork.rivals, since: fork.parent, path) {
            choice.isDisputed = true
            choice.rivals += fork.rivals
        }
        // Whoever recovers the vault chooses who stays. Whoever only changes
        // the code doesn't.
        let chosen = versions.last { path.contains($0.id) && isRecovery($0) }?.version ?? 0
        unopposed = unopposed.filter { $0.value >= chosen }
        // Nor does a change of the code end a fight. Whoever was on a side
        // makes its removals again, and then it goes on.
        undecided = undecided.filter { $0.value >= chosen && mine.contains($0.key) }
        choice.overruled = overruled.subtracting(unopposed.keys).subtracting(undecided.keys)
        var lost = standing.filter { alive.contains($0.key) && !path.contains($0.key) }
        for id in unopposed.keys { lost[id] = .counts }
        for id in undecided.keys { lost[id] = .open }
        addDoubts(to: &choice, path: path, since: chosen)
        addLost(to: &choice, path: path, mine: mine, lost)
        return .follow(choice)
    }

    private func addDoubts(to choice: inout Choice, path: Set<Data>, since chosen: Int) {
        /// By version that isn't followed, whom it and those before it removed
        /// since they left the path, and the number of the version where.
        var sides: [Data: (removed: Set<String>, fork: Int)] = [:]
        let known = Set(versions.filter { path.contains($0.id) }.flatMap { [$0.payload.keyID] + $0.payload.earlier.map(\.keyID) })
        /// The devices that any of `devices` added on the path after version
        /// `fork`, and that these added.
        func heirs(of devices: Set<String>, after fork: Int) -> Set<String> {
            var adders = devices, result: Set<String> = []
            for version in versions where version.version > fork && path.contains(version.id) && adders.contains(version.payload.signer) {
                let added = Set(version.payload.devices.map(\.id)).subtracting(byID[version.payload.parent]?.payload.devices.map(\.id) ?? [])
                adders.formUnion(added)
                result.formUnion(added)
            }
            return result
        }
        for version in versions where !path.contains(version.id) {
            guard let parent = byID[version.payload.parent] else { continue }
            let before = sides[parent.id] ?? ([], parent.version), gone = removed[version.id] ?? []
            sides[version.id] = (before.removed.union(gone), before.fork)
            guard before.fork >= chosen else { continue }
            if !gone.isEmpty { choice.doubts.append(Doubt(signer: version.payload.signer, removed: gone, heirs: heirs(of: gone, after: before.fork))) }
            if !known.contains(version.payload.keyID) {
                let all = before.removed.union(gone)
                choice.withheld[version.payload.keyID, default: []].formUnion(all.union(heirs(of: all, after: before.fork)))
            }
        }
    }

    /// Whether a version uses the recovery code to say who is in the vault,
    /// and not to change the code.
    private func isRecovery(_ version: Keyring.Checked) -> Bool {
        guard version.payload.signer == Keyring.recoveryID, let parent = byID[version.payload.parent] else { return false }
        return version.payload.recovery == parent.payload.recovery
    }

    /// Whether some device may still be on another side, where the recovery
    /// code was changed too. No use of a code brings those sides together. It's
    /// over once every device from before they parted has followed this one,
    /// or the person has given it up in a change on this side.
    private func isOpen(_ own: Keyring.Checked, next rivals: [Data], since parent: Keyring.Checked, _ path: Set<Data>) -> Bool {
        // A device that followed something on this side before the code was
        // changed there may have left since. Afterwards none can.
        let side = descendants(of: own), change = versions.first {
            side.contains($0.id) && path.contains($0.id) && $0.payload.recovery != parent.payload.recovery
        }
        let followers = change.flatMap { below[$0.id]?.followers } ?? [], others = rivals.compactMap { byID[$0] }.map(descendants)
        let settling = versions.filter { version in
            guard path.contains(version.id), version.version > own.version, let settles = version.payload.settles else { return false }
            return others.allSatisfy { !$0.isDisjoint(with: settles) }
        }
        return parent.payload.devices.contains { device in
            !followers.contains(device.id) && settling.allSatisfy { $0.payload.devices.contains { $0.id == device.id } }
        }
    }

    /// The versions that devices may follow: one, or where devices removed
    /// each other, what each side comes to.
    func sides() -> [Keyring.Checked] {
        var result: [Keyring.Checked] = [], open: [Data?] = [nil], seen: Set<Data?> = []
        while let next = open.popLast() {
            guard seen.insert(next).inserted else { continue }
            switch outcome(following: next, mayStay: false) {
            case .follow(let choice): if !result.contains(where: { $0.id == choice.version.id }) { result.append(choice.version) }
            case .stalemate(let children): open += children.map(\.id)
            case nil: break
            }
        }
        return result.sorted { $0.id.hex < $1.id.hex }
    }

    /// Finds the changes in versions that aren't followed and that must be made
    /// again: those of a device that's still in the vault, even where it built
    /// on a version that is void, and removals that this device followed.
    private func addLost(to choice: inout Choice, path: Set<Data>, mine: Set<Data>, _ lost: [Data: Standing]) {
        let current = Set(choice.version.payload.devices.map(\.id)), gone = Set(choice.version.payload.removed.map(\.id))
        let candidates = versions.filter { lost[$0.id] != nil && byID[$0.payload.parent] != nil }
        let isSigned = { (version: Keyring.Checked) in version.payload.signer == Keyring.recoveryID || current.contains(version.payload.signer) }
        let removedElsewhere = candidates.filter(isSigned).reduce(into: Set<String>()) { $0.formUnion(removed[$1.id] ?? []) }
        // Nobody else adds what a device added that may be stolen. It does so
        // itself, if it's not.
        let doubted = choice.doubts.reduce(into: Set<String>()) { $0.formUnion($1.removed.union($1.heirs)) }
        var removals: [String: LostRemoval] = [:], additions: Set<String> = []
        for version in candidates {
            let wasFollowed = mine.contains(version.id)
            // Its signer may be out since, but what it did before counts.
            guard isSigned(version) || (wasFollowed && lost[version.id] == .counts) else { continue }
            // Where the code was changed meanwhile, both sides may still be
            // listed. Each speaks for itself.
            if lost[version.id] == .open, !wasFollowed { continue }
            for entry in version.payload.removed where removed[version.id]?.contains(entry.id) == true && current.contains(entry.id) {
                let counts = lost[version.id] == .counts
                if let known = removals[entry.id], known.wasFollowed || known.counts || !(wasFollowed || counts) { continue }
                removals[entry.id] = LostRemoval(device: entry, wasFollowed: wasFollowed, counts: counts, at: version.payload.createdAt)
            }
            // A device that took a new ID does that again itself.
            guard isSigned(version), !doubted.contains(version.payload.signer), !version.payload.removed.contains(where: { $0.id == version.payload.signer }),
                  let parent = byID[version.payload.parent] else { continue }
            for device in version.payload.devices where !parent.payload.devices.contains(where: { $0.id == device.id })
                && !current.contains(device.id) && !gone.contains(device.id) && !removedElsewhere.contains(device.id) && additions.insert(device.id).inserted {
                choice.lostAdditions.append(LostAddition(device: device, version: version))
            }
        }
        choice.lostRemovals = removals.values.sorted { $0.device.id < $1.device.id }
    }

    private func descendants(of version: Keyring.Checked) -> Set<Data> {
        var result: Set<Data> = [version.id]
        for other in versions where result.contains(other.payload.parent) { result.insert(other.id) }
        return result
    }

    /// The IDs of a version and those it descends from.
    func lineage(of id: Data) -> Set<Data> {
        var result: Set<Data> = [], next = id
        while let version = byID[next], result.insert(version.id).inserted { next = version.payload.parent }
        return result
    }

    /// Whether every device of a version followed it or one that descends
    /// from it. Then none of them still writes a version next to it.
    func isSettled(_ id: Data) -> Bool {
        guard let version = byID[id] else { return false }
        if Set(version.payload.devices.map(\.id)).isSubset(of: below[id]?.followers ?? []) { return true }
        return (children[id] ?? []).contains { isSettled($0.id) }
    }

    func version(_ id: Data) -> Keyring.Checked? { byID[id] }

    /// When the recovery code of a version was set.
    func recoverySince(_ id: Data) -> Date? {
        guard let version = version(id) else { return nil }
        let lineage = lineage(of: id)
        return versions.first { lineage.contains($0.id) && $0.payload.recovery == version.payload.recovery }?.payload.createdAt
    }
}
