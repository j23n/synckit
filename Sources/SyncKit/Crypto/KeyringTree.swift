import Crypto
import Foundation

/// Every valid version of one vault's keyring, and the rules by which devices
/// follow the same one (docs/FORMAT.md, "Forks").
///
/// What a device that follows nothing yet would follow depends only on the
/// versions and acknowledgments, not on the order they were seen in. A device
/// that already follows one never leaves it for a side that a device it saw
/// removed had a hand in.
struct KeyringTree {
    /// Version 1 first, and parents before children.
    let versions: [Keyring.Checked]
    private let byID: [Data: Keyring.Checked]
    private let children: [Data: [Keyring.Checked]]
    private let sides: [Data: Side]

    /// What a version and all that descend from it say together.
    private struct Side {
        var signers: Set<String> = []
        /// Whom they removed: devices that another one removed, and recovery
        /// keys that were replaced.
        var removed: Set<String> = []
        /// The devices that acknowledged or signed one of them.
        var followers: Set<String> = []

        mutating func add(_ other: Side) {
            signers.formUnion(other.signers)
            removed.formUnion(other.removed)
            followers.formUnion(other.followers)
        }
    }

    /// - Parameter acks: by device, the IDs (hex) of the versions it followed.
    ///   Each checked against the keys in that version.
    init(_ versions: [Keyring.Checked], acks: [String: Set<String>]) {
        self.versions = versions
        byID = Dictionary(versions.map { ($0.id, $0) }) { first, _ in first }
        children = Dictionary(grouping: versions.dropFirst()) { $0.payload.parent }
        var followers: [String: Set<String>] = [:]
        for (device, ids) in acks { for id in ids { followers[id, default: []].insert(device) } }
        var sides: [Data: Side] = [:]
        for version in versions.reversed() {
            guard let parent = byID[version.payload.parent] else { continue }
            var own = Side(signers: [Self.signer(of: version, parent: parent)], removed: Self.removed(by: version, parent: parent),
                           followers: followers[version.id.hex] ?? [])
            own.followers.insert(version.payload.signer)
            sides[version.id, default: Side()].add(own)
            if let side = sides[version.id] { sides[parent.id, default: Side()].add(side) }
        }
        self.sides = sides
    }

    /// What a recovery key is called among signers, so that one that was
    /// replaced counts as removed.
    private static func name(of recovery: PublicKeys) -> String {
        "recovery/" + Data(SHA256.hash(data: recovery.agreement + recovery.mldsa + recovery.p256)).hex
    }

    private static func signer(of version: Keyring.Checked, parent: Keyring.Checked) -> String {
        version.payload.signer == Keyring.recoveryID ? name(of: parent.payload.recovery) : version.payload.signer
    }

    /// The devices a version removes, but not one that removes itself, as
    /// when it takes a new ID, and the recovery key it replaces.
    private static func removed(by version: Keyring.Checked, parent: Keyring.Checked) -> Set<String> {
        var result = Set(version.payload.removed.map(\.id)).subtracting(parent.payload.removed.map(\.id))
        result.remove(version.payload.signer)
        if version.payload.recovery != parent.payload.recovery { result.insert(name(of: parent.payload.recovery)) }
        return result
    }

    enum Outcome {
        /// The version to follow. `isDisputed` when this device stays on a
        /// side that the others needn't agree with.
        case follow(Keyring.Checked, isDisputed: Bool)
        /// Children of this version removed each other's signers, and only
        /// the recovery code settles it.
        case stalemate(after: Keyring.Checked)
    }

    /// Goes from version 1 to the version to follow.
    ///
    /// - Parameter current: the ID of the version this device follows, if it
    ///   follows one.
    func outcome(following current: Data? = nil) -> Outcome? {
        guard var version = versions.first else { return nil }
        let mine = current.map(lineage) ?? []
        var isDisputed = false
        while let siblings = children[version.id], !siblings.isEmpty {
            let winner = winner(of: siblings, parent: version), own = siblings.first { mine.contains($0.id) }
            switch (winner, own) {
            case (nil, nil): return .stalemate(after: version)
            case (nil, let own?):
                isDisputed = true
                version = own
            case (let winner?, let own?) where winner.id != own.id && mayNotLeave(own, for: winner, parent: version, mine: mine):
                isDisputed = true
                version = own
            case (let winner?, _): version = winner
            }
        }
        return .follow(version, isDisputed: isDisputed)
    }

    private func side(_ version: Keyring.Checked) -> Side { sides[version.id] ?? Side() }

    /// Whether this device follows a version that removed someone who signed
    /// on the other side. Going there would let whoever was removed back in.
    /// Only the recovery code may do that.
    private func mayNotLeave(_ own: Keyring.Checked, for other: Keyring.Checked, parent: Keyring.Checked, mine: Set<Data>) -> Bool {
        let recovery = Self.name(of: parent.payload.recovery)
        if side(other).signers.contains(recovery), !side(own).signers.contains(recovery) { return false }
        let removed = versions.reduce(into: Set<String>()) { result, version in
            guard mine.contains(version.id), version.version > parent.version, let before = byID[version.payload.parent] else { return }
            result.formUnion(Self.removed(by: version, parent: before))
        }
        return !removed.isDisjoint(with: side(other).signers)
    }

    private func winner(of siblings: [Keyring.Checked], parent: Keyring.Checked) -> Keyring.Checked? {
        // The recovery code goes before everything.
        let recovery = Self.name(of: parent.payload.recovery)
        let recovered = siblings.filter { side($0).signers.contains(recovery) }
        let candidates = recovered.isEmpty ? siblings : recovered
        let devices = Set(parent.payload.devices.map(\.id))
        let counts = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, side($0).followers.intersection(devices).count) })
        func count(_ version: Keyring.Checked) -> Int { counts[version.id] ?? 0 }
        func removes(_ a: Keyring.Checked, _ b: Keyring.Checked) -> Bool { !side(a).removed.isDisjoint(with: side(b).signers) }

        // A side is out when another removed one of its signers, unless it
        // removed one of the other's too and as many devices followed it.
        let standing = candidates.filter { version in
            !candidates.contains { other in
                other.id != version.id && removes(other, version) && !(removes(version, other) && count(version) >= count(other))
            }
        }
        guard let best = (standing.isEmpty ? candidates : standing).min(by: { (count($1), $0.id.hex) < (count($0), $1.id.hex) }) else { return nil }
        let isTied = candidates.contains { $0.id != best.id && count($0) == count(best) && (standing.isEmpty || (removes($0, best) && removes(best, $0))) }
        return isTied ? nil : best
    }

    /// The IDs of a version and those it descends from.
    func lineage(of id: Data) -> Set<Data> {
        var result: Set<Data> = [], next = id
        while let version = byID[next], result.insert(version.id).inserted { next = version.payload.parent }
        return result
    }

    /// Whether every device of a version followed it or one that descends
    /// from it. Then none of them follows a version next to it.
    func isSettled(_ id: Data) -> Bool {
        guard let version = byID[id] else { return false }
        if Set(version.payload.devices.map(\.id)).isSubset(of: side(version).followers) { return true }
        return (children[id] ?? []).contains { isSettled($0.id) }
    }

    /// Devices that a version which lost removed, by someone `ring` still
    /// trusts, and that `ring` still has.
    func lostRemovals(after ring: Keyring.Checked, before date: Date) -> Set<String> {
        let lineage = lineage(of: ring.id), current = Set(ring.payload.devices.map(\.id))
        return versions.reduce(into: []) { result, version in
            guard !lineage.contains(version.id), version.payload.createdAt < date, current.contains(version.payload.signer),
                  let parent = byID[version.payload.parent] else { return }
            result.formUnion(Self.removed(by: version, parent: parent).intersection(current))
        }
    }

    func version(_ id: Data) -> Keyring.Checked? { byID[id] }

    /// When the recovery code of a version was set.
    func recoverySince(_ id: Data) -> Date? {
        guard let version = version(id) else { return nil }
        let lineage = lineage(of: id)
        return versions.first { lineage.contains($0.id) && $0.payload.recovery == version.payload.recovery }?.payload.createdAt
    }
}
