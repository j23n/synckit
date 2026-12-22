import Crypto
import Foundation

/// Every valid version of one vault's keyring, and the rules by which all
/// devices follow the same one (docs/FORMAT.md, "Forks").
///
/// The outcome depends only on the versions and acknowledgments, not on the
/// order they were seen in, so devices that see the same follow the same.
struct KeyringTree {
    /// Version 1 first, and parents before children.
    let versions: [Keyring.Checked]
    private let children: [Data: [Keyring.Checked]]
    /// The signers that a version or one that descends from it removed.
    private let removed: [Data: Set<String>]
    /// Who signed a version or one that descends from it.
    private let signers: [Data: Set<String>]
    /// The devices that acknowledged or signed a version or one that
    /// descends from it.
    private let acknowledged: [Data: Set<String>]

    /// - Parameter acks: by device, the IDs (hex) of the versions it followed.
    ///   Each checked against the keys in that version.
    init(_ versions: [Keyring.Checked], acks: [String: Set<String>]) {
        self.versions = versions
        let byID = Dictionary(versions.map { ($0.id, $0) }) { first, _ in first }
        var devices: [String: Set<String>] = [:]
        for (device, ids) in acks { for id in ids { devices[id, default: []].insert(device) } }
        children = Dictionary(grouping: versions.dropFirst()) { $0.payload.parent }
        var removed: [Data: Set<String>] = [:], acknowledged: [Data: Set<String>] = [:], signers: [Data: Set<String>] = [:]
        for version in versions.reversed() {
            if let parent = byID[version.payload.parent] {
                var own = Set(version.payload.removed.map(\.id)).subtracting(parent.payload.removed.map(\.id))
                if version.payload.recovery != parent.payload.recovery { own.insert(Self.name(of: parent.payload.recovery)) }
                removed[version.id, default: []].formUnion(own)
                removed[parent.id, default: []].formUnion(removed[version.id] ?? [])
                signers[version.id, default: []].insert(Self.signer(of: version, parent: parent))
                signers[parent.id, default: []].formUnion(signers[version.id] ?? [])
            }
            acknowledged[version.id, default: []].formUnion((devices[version.id.hex] ?? []).union([version.signed.signer]))
            acknowledged[version.payload.parent, default: []].formUnion(acknowledged[version.id] ?? [])
        }
        self.removed = removed
        self.signers = signers
        self.acknowledged = acknowledged
    }

    /// What a recovery key is called among signers, so that one that was
    /// replaced counts as removed.
    private static func name(of recovery: PublicKeys) -> String {
        "recovery/" + Data(SHA256.hash(data: recovery.agreement + recovery.mldsa + recovery.p256)).hex
    }

    private static func signer(of version: Keyring.Checked, parent: Keyring.Checked) -> String {
        version.signed.signer == Keyring.recoveryID ? name(of: parent.payload.recovery) : version.signed.signer
    }

    enum Outcome {
        /// The version to follow.
        case follow(Keyring.Checked)
        /// Children of this version removed each other's signers, and only
        /// the recovery code settles it.
        case stalemate(after: Keyring.Checked)
    }

    /// Goes from version 1 to the version every device follows.
    ///
    /// - Parameter current: the ID of the version this device follows. When
    ///   signers removed each other, the acknowledgments may favor another
    ///   side than the one this device is on. It never changes sides then:
    ///   that takes the recovery code.
    func outcome(following current: Data? = nil) -> Outcome? {
        guard var version = versions.first else { return nil }
        let mine = current.map(lineage) ?? []
        while let siblings = children[version.id], !siblings.isEmpty {
            guard let winner = winner(of: siblings, parent: version, mine: mine) else { return .stalemate(after: version) }
            version = winner
        }
        return .follow(version)
    }

    private func winner(of siblings: [Keyring.Checked], parent: Keyring.Checked, mine: Set<Data>) -> Keyring.Checked? {
        // One whose signer another side removed is out, also when that one is
        // out itself. Two by the same device don't put each other out. Two by
        // the same recovery code do: when the person replaced it, whoever has
        // the old one may have signed the other.
        let candidates = siblings.filter { child in
            let signer = Self.signer(of: child, parent: parent), isRecovery = child.signed.signer == Keyring.recoveryID
            return !siblings.contains {
                $0.id != child.id && (isRecovery || Self.signer(of: $0, parent: parent) != signer) && removed[$0.id]?.contains(signer) == true
            }
        }
        guard candidates.isEmpty else {
            let byRecovery = candidates.filter { $0.signed.signer == Keyring.recoveryID }
            return (byRecovery.isEmpty ? candidates : byRecovery).min { $0.id.hex < $1.id.hex }
        }
        // They removed each other. The side where the recovery code was used
        // since wins, unless the code was replaced on another one.
        let recovery = Self.name(of: parent.payload.recovery)
        if !siblings.contains(where: { removed[$0.id]?.contains(recovery) == true }) {
            let recovered = siblings.filter { signers[$0.id]?.contains(recovery) == true }
            if recovered.count == 1 { return recovered[0] }
        }
        // Otherwise the one that more of the parent's devices
        // followed wins, so that a device that was removed long ago can't
        // write a version next to an old one and win.
        let devices = Set(parent.payload.devices.map(\.id))
        let counts = siblings.map { (version: $0, count: acknowledged[$0.id]?.intersection(devices).count ?? 0) }
        guard let most = counts.map(\.count).max(), let only = counts.first(where: { $0.count == most }),
              !counts.contains(where: { $0.count == most && $0.version.id != only.version.id }) else { return nil }
        guard mine.contains(only.version.id) || !siblings.contains(where: { mine.contains($0.id) }) else { return nil }
        return only.version
    }

    /// The IDs of a version and those it descends from.
    func lineage(of id: Data) -> Set<Data> {
        var result: Set<Data> = [], next = id
        for version in versions.reversed() where version.id == next {
            result.insert(version.id)
            next = version.payload.parent
        }
        return result
    }

    /// Whether every device of a version followed it or one that descends
    /// from it. Then none of them has a version next to it that could still
    /// win.
    func isSettled(_ id: Data) -> Bool {
        guard let version = versions.first(where: { $0.id == id }) else { return false }
        if Set(version.payload.devices.map(\.id)).isSubset(of: acknowledged[id] ?? []) { return true }
        return (children[id] ?? []).contains { isSettled($0.id) }
    }

    func version(_ id: Data) -> Keyring.Checked? { versions.first { $0.id == id } }

    /// When the recovery code of a version was set.
    func recoverySince(_ id: Data) -> Date? {
        guard let version = version(id) else { return nil }
        let lineage = lineage(of: id)
        return versions.first { lineage.contains($0.id) && $0.payload.recovery == version.payload.recovery }?.payload.createdAt
    }
}
