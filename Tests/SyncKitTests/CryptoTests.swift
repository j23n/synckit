import Crypto
import Foundation
import Testing
@testable import SyncKit

private let app = "com.example.notes"

@Suite struct CryptoTests {
    @Test func recoveryCodesReadBackAndCatchTypos() throws {
        let code = RecoveryCode()
        #expect(code.groups.count == 8)
        #expect(RecoveryCode(code.text.lowercased()) == code)
        #expect(RecoveryCode(code.groups.joined(separator: "-")) == code)
        var characters = Array(code.text.replacingOccurrences(of: " ", with: ""))
        characters[3] = characters[3] == "A" ? "B" : "A"
        #expect(RecoveryCode(String(characters)) == nil)
        let again = try #require(RecoveryCode(code.text)).keys(app: app).publicKeys
        #expect(try code.keys(app: app).publicKeys == again)
    }

    @Test func pairingCodesHaveTwentyCharactersAndNameTheApp() throws {
        let code = PairingCode(app: app)
        #expect(code.groups.count == 5)
        #expect(code.qrContent.hasPrefix("j23n-pair:com.example.notes:"))
        #expect(PairingCode(code.qrContent, app: app) == code)
        #expect(PairingCode(code.text, app: app) == code)
        #expect(PairingCode("j23n-pair:com.example.other:" + code.text.replacingOccurrences(of: " ", with: ""), app: app) == nil)
        #expect(PairingCode(String(code.text.dropLast()), app: app) == nil)
        #expect(code.place != PairingCode(app: app).place)
    }

    @Test func sealedObjectsOpenOnlyUnderTheirName() throws {
        let sealer = Sealer(vault: UUID().uuidString.lowercased(), current: SymmetricKey(size: .bits256))
        let sealed = try sealer.seal(Data("hello".utf8), name: "log/a/1")
        #expect(try sealer.open(sealed, name: "log/a/1") == Data("hello".utf8))
        #expect(throws: SyncError.self) { try sealer.open(sealed, name: "log/a/2") }
        var changed = sealed
        changed[changed.count - 1] ^= 1
        #expect(throws: SyncError.self) { try sealer.open(changed, name: "log/a/1") }
    }

    @Test func paddingHidesSizes() {
        #expect(Wire.pad(Data(count: 10)).count == 4096)
        #expect(Wire.pad(Data(count: 4092)).count == 4096)
        #expect(Wire.paddedSize(4097) == 4608)
        #expect(Wire.paddedSize(1_000_000) == 1_048_576)
        for size in [5000, 70_000, 3_000_000] {
            let padded = Wire.paddedSize(size + 4)
            #expect(Double(padded) <= Double(size + 4) * 1.125)
        }
        let unpadded = try? Wire.unpad(Wire.pad(Data([1, 2, 3])))
        #expect(unpadded == Data([1, 2, 3]))
    }

    @Test func keyringForksPickTheSameWinner() throws {
        let deviceA = UUID().uuidString.lowercased(), deviceB = UUID().uuidString.lowercased()
        let keysA = try PrivateKeys.generate(enclave: false), keysB = try PrivateKeys.generate(enclave: false)
        let recovery = try RecoveryCode().keys(app: app)
        let first = try Keyring.create(app: app, device: deviceA, keys: keysA, details: .init(name: "A", kind: "mac"), recovery: recovery, now: Date())
        let second = try first.child(signer: deviceA, keys: keysA, now: Date()) { payload, details in
            payload.devices.append(.init(id: deviceB, keys: keysB.publicKeys, addedAt: Date()))
            details[deviceB] = .init(name: "B", kind: "iphone")
        }
        #expect(Keyring.isValidChild(second.checked, of: first.checked))
        // A removes B while B adds a device: B's version loses, whatever its hash.
        let removal = try second.child(signer: deviceA, keys: keysA, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, _ in
            payload.devices.removeAll { $0.id == deviceB }
            payload.removed.append(.init(id: deviceB, keys: keysB.publicKeys, lastLog: 0))
        }
        let other = UUID().uuidString.lowercased()
        let addition = try second.child(signer: deviceB, keys: keysB, now: Date()) { payload, _ in
            payload.devices.append(.init(id: other, keys: keysA.publicKeys, addedAt: Date()))
        }
        #expect(Keyring.isValidChild(removal.checked, of: second.checked))
        #expect(Keyring.isValidChild(addition.checked, of: second.checked))
        #expect(winner(after: [first, second], [removal, addition]) == removal.id)
        #expect(winner(after: [first, second], [addition, removal]) == removal.id)
        // A removal without a new vault key isn't valid.
        let sameKey = try second.child(signer: deviceA, keys: keysA, now: Date()) { payload, _ in
            payload.devices.removeAll { $0.id == deviceB }
            payload.removed.append(.init(id: deviceB, keys: keysB.publicKeys, lastLog: 0))
        }
        #expect(!Keyring.isValidChild(sameKey.checked, of: second.checked))
        // A version signed by a device that isn't in the parent isn't valid.
        let forged = try first.child(signer: deviceB, keys: keysB, now: Date()) { _, _ in }
        #expect(!Keyring.isValidChild(forged.checked, of: first.checked))

        // Two siblings that remove each other's signers: only the recovery code settles it.
        let byB = try second.child(signer: deviceB, keys: keysB, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, _ in
            payload.devices.removeAll { $0.id == deviceA }
            payload.removed.append(.init(id: deviceA, keys: keysA.publicKeys, lastLog: 0))
        }
        #expect(winner(after: [first, second], [removal, byB]) == nil)
        let settled = try second.child(signer: Keyring.recoveryID, keys: recovery, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, _ in
            payload.devices.removeAll { $0.id == deviceB }
            payload.removed.append(.init(id: deviceB, keys: keysB.publicKeys, lastLog: 0))
        }
        #expect(winner(after: [first, second], [removal, byB, settled]) == settled.id)
    }

    /// The ID of the version that `siblings` settle on, or nil for a
    /// stalemate.
    private func winner(after chain: [Keyring], _ siblings: [Keyring], acks: [(String, Keyring)] = [], following: Keyring? = nil) -> Data? {
        let byDevice = Dictionary(grouping: acks, by: \.0).mapValues { Set($0.map(\.1.id.hex)) }
        let tree = KeyringTree((chain + siblings).map(\.checked), acks: byDevice)
        guard case .follow(let version)? = tree.outcome(following: following?.id) else { return nil }
        return version.id
    }

    /// Devices that removed each other, in a chain, stop everywhere. What
    /// the others followed settles it, but nobody changes sides.
    @Test func removalsThatCrossAndOldDevices() throws {
        let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }
        let keys = try (0..<3).map { _ in try PrivateKeys.generate(enclave: false) }
        let recovery = try RecoveryCode().keys(app: app), newRecovery = try RecoveryCode().keys(app: app)
        let first = try Keyring.create(app: app, device: ids[0], keys: keys[0], details: .init(name: "A", kind: "mac"), recovery: recovery, now: Date())
        let all = try first.child(signer: ids[0], keys: keys[0], now: Date()) { payload, details in
            for index in 1..<3 {
                payload.devices.append(.init(id: ids[index], keys: keys[index].publicKeys, addedAt: Date()))
                details[ids[index]] = .init(name: "\(index)", kind: "mac")
            }
        }
        func removal(after parent: Keyring, by signer: Int?, of removed: Int...) throws -> Keyring {
            try parent.child(signer: signer.map { ids[$0] } ?? Keyring.recoveryID, keys: signer.map { keys[$0] } ?? recovery, now: Date(),
                             newKey: SymmetricKey(size: .bits256)) { payload, _ in
                for index in removed {
                    payload.devices.removeAll { $0.id == ids[index] }
                    payload.removed.append(.init(id: ids[index], keys: keys[index].publicKeys, lastLog: 0))
                }
            }
        }
        let chain = [first, all]
        let aRemovesB = try removal(after: all, by: 0, of: 1), bRemovesC = try removal(after: all, by: 1, of: 2), cRemovesA = try removal(after: all, by: 2, of: 0)
        for siblings in [[aRemovesB, bRemovesC, cRemovesA], [cRemovesA, bRemovesC, aRemovesB], [bRemovesC, aRemovesB, cRemovesA]] {
            #expect(winner(after: chain, siblings) == nil)
        }
        // B's removal of C is out, but it still puts C's removal of A out.
        #expect(winner(after: chain, [aRemovesB, bRemovesC]) == aRemovesB.id)
        #expect(winner(after: chain, [aRemovesB, bRemovesC, try removal(after: all, by: nil, of: 0, 1)]) != aRemovesB.id)

        // A adds nothing, and removes C later. C, whose keys someone has now,
        // writes a version next to the old one that removes the others.
        let step = try all.child(signer: ids[0], keys: keys[0], now: Date()) { _, _ in }
        let later = try removal(after: step, by: 0, of: 2)
        let harmless = try all.child(signer: ids[2], keys: keys[2], now: Date()) { _, _ in }
        #expect(winner(after: chain, [step, later, harmless]) == later.id)
        let forged = try removal(after: all, by: 2, of: 0, 1)
        let acks = [(ids[0], step), (ids[1], later), (ids[2], forged)]
        #expect(winner(after: chain, [step, later, forged], acks: acks) == later.id)
        #expect(winner(after: chain, [step, later, forged], acks: [acks[0], acks[2]]) == nil)
        // More followed C, but A never changes sides without the code.
        let crossed = [(ids[0], later), (ids[1], forged), (ids[2], forged)]
        #expect(winner(after: chain, [step, later, forged], acks: crossed) == forged.id)
        #expect(winner(after: chain, [step, later, forged], acks: crossed, following: later) == nil)
        #expect(winner(after: chain, [step, later, forged], acks: crossed, following: forged) == forged.id)

        // The same for someone with a recovery code that was replaced.
        let changed = try step.child(signer: ids[0], keys: keys[0], now: Date(), newKey: SymmetricKey(size: .bits256), proof: newRecovery,
                                     approval: recovery) { payload, _ in
            payload.recovery = newRecovery.publicKeys
        }
        #expect(Keyring.isValidChild(changed.checked, of: step.checked))
        let byOldCode = try removal(after: all, by: nil, of: 0, 1, 2)
        #expect(winner(after: chain, [step, changed, byOldCode], acks: [(ids[0], changed)]) == changed.id)
        #expect(winner(after: chain, [step, byOldCode], acks: [(ids[0], step)]) == byOldCode.id)

        let tree = KeyringTree([first, all, step, later].map(\.checked), acks: [ids[0]: [later.id.hex], ids[1]: [step.id.hex]])
        #expect(!tree.isSettled(later.id))
        #expect(!tree.isSettled(all.id))
        #expect(tree.isSettled(first.id))
        #expect(KeyringTree([first, all, step, later].map(\.checked), acks: [ids[0]: [later.id.hex], ids[1]: [later.id.hex]]).isSettled(all.id))
    }

    /// Changing the recovery code takes a device, the current code and the
    /// new one.
    @Test func theCodeChangesOnlyWithADeviceAndBothCodes() throws {
        let device = UUID().uuidString.lowercased(), keys = try PrivateKeys.generate(enclave: false)
        let recovery = try RecoveryCode().keys(app: app), new = try RecoveryCode().keys(app: app), other = try RecoveryCode().keys(app: app)
        let first = try Keyring.create(app: app, device: device, keys: keys, details: .init(name: "A", kind: "mac"), recovery: recovery, now: Date())
        func change(signer: String, _ signing: PrivateKeys, proof: PrivateKeys?, approval: PrivateKeys?, newKey: Bool = true) throws -> Bool {
            let changed = try first.child(signer: signer, keys: signing, now: Date(), newKey: newKey ? SymmetricKey(size: .bits256) : nil,
                                          proof: proof, approval: approval) { payload, _ in payload.recovery = new.publicKeys }
            return Keyring.isValidChild(changed.checked, of: first.checked)
        }
        #expect(try change(signer: device, keys, proof: new, approval: recovery))
        #expect(try !change(signer: Keyring.recoveryID, recovery, proof: new, approval: recovery))
        #expect(try !change(signer: device, keys, proof: nil, approval: recovery))
        #expect(try !change(signer: device, keys, proof: other, approval: recovery))
        #expect(try !change(signer: device, keys, proof: new, approval: nil))
        #expect(try !change(signer: device, keys, proof: new, approval: other))
        #expect(try !change(signer: device, keys, proof: new, approval: recovery, newKey: false))
    }

    /// The vault was recovered, and the code changed after that. Whoever has
    /// the old code can't write a version next to the recovery and win.
    @Test func anOldCodeLosesNextToTheRecoveryItMade() throws {
        let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }
        let keys = try (0..<3).map { _ in try PrivateKeys.generate(enclave: false) }
        let recovery = try RecoveryCode().keys(app: app), new = try RecoveryCode().keys(app: app)
        let first = try Keyring.create(app: app, device: ids[0], keys: keys[0], details: .init(name: "A", kind: "mac"), recovery: recovery, now: Date())
        func recover(adding index: Int) throws -> Keyring {
            try first.child(signer: Keyring.recoveryID, keys: recovery, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, _ in
                payload.devices = [.init(id: ids[index], keys: keys[index].publicKeys, addedAt: Date())]
                payload.removed = [.init(id: ids[0], keys: keys[0].publicKeys, lastLog: 0)]
            }
        }
        // Repeated, because the lowest ID would win otherwise.
        for _ in 0..<4 {
            let recovered = try recover(adding: 1), byOldCode = try recover(adding: 2)
            let changed = try recovered.child(signer: ids[1], keys: keys[1], now: Date(), newKey: SymmetricKey(size: .bits256), proof: new,
                                              approval: recovery) { payload, _ in payload.recovery = new.publicKeys }
            #expect(winner(after: [first], [recovered, changed, byOldCode]) == changed.id)
        }
    }

    /// The store can't make a new version by re-encoding the wrapper.
    @Test func aVersionsIDIsItsPayloads() throws {
        let device = UUID().uuidString.lowercased()
        let keys = try PrivateKeys.generate(enclave: false)
        let first = try Keyring.create(app: app, device: device, keys: keys, details: .init(name: "A", kind: "mac"),
                                       recovery: RecoveryCode().keys(app: app), now: Date())
        var signed = first.checked.signed
        signed.signatures.p256 = try keys.sign(Keyring.message(signed.payload)).p256
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let rewrapped = try Keyring.decode(encoder.encode(signed))
        #expect(rewrapped.object != first.object)
        #expect(rewrapped.id == first.id)
        #expect(Keyring.isValidFirst(rewrapped, app: app))
    }

    /// What an earlier version says about a device never changes.
    @Test func aVersionCantChangeWhatEarlierOnesSay() throws {
        let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }
        let keys = try (0..<3).map { _ in try PrivateKeys.generate(enclave: false) }
        let first = try Keyring.create(app: app, device: ids[0], keys: keys[0], details: .init(name: "A", kind: "mac"),
                                       recovery: RecoveryCode().keys(app: app), now: Date())
        func child(of parent: Keyring, newKey: Bool = true, _ change: (inout Keyring.Payload) -> Void) throws -> Keyring {
            try parent.child(signer: ids[0], keys: keys[0], now: Date(), newKey: newKey ? SymmetricKey(size: .bits256) : nil) { payload, _ in change(&payload) }
        }
        let both = try child(of: first, newKey: false) { $0.devices.append(.init(id: ids[1], keys: keys[1].publicKeys, addedAt: Date())) }
        let removed = try child(of: both) { payload in
            payload.devices.removeLast()
            payload.removed.append(.init(id: ids[1], keys: keys[1].publicKeys, lastLog: 5))
        }
        #expect(Keyring.isValidChild(both.checked, of: first.checked))
        #expect(Keyring.isValidChild(removed.checked, of: both.checked))
        let bad: [Keyring] = [
            try child(of: removed) { $0.removed[0].lastLog = 9 },
            try child(of: removed) { $0.removed = [] },
            try child(of: removed) { $0.removed.append($0.removed[0]) },
            try child(of: removed) { $0.devices.append(.init(id: ids[1], keys: keys[1].publicKeys, addedAt: Date())) },
        ]
        for version in bad { #expect(!Keyring.isValidChild(version.checked, of: removed.checked)) }
        let alsoBad: [Keyring] = [
            try child(of: both) { $0.devices[1].keys = keys[2].publicKeys },
            // Gone without being removed, or removed without having been there.
            try child(of: both) { $0.devices.removeLast() },
            try child(of: both) { $0.removed.append(.init(id: ids[2], keys: keys[2].publicKeys, lastLog: 0)) },
        ]
        for version in alsoBad { #expect(!Keyring.isValidChild(version.checked, of: both.checked)) }
    }

    /// Values worked out once and written down: another implementation, or
    /// a later version of this one, must get the same.
    @Test func derivedValuesNeverChange() throws {
        let vault = "00000000-0000-4000-8000-000000000000"
        let key = SymmetricKey(data: Data(repeating: 7, count: 32))
        #expect(Sealer.keyID(key, vault: vault).hex == Fixed.keyID)
        let code = try #require(PairingCode("ABCD EFGH JKLM NPQR STUV", app: app))
        #expect(code.place == Fixed.place)
        let recovery = try #require(RecoveryCode(Fixed.recoveryCode)).keys(app: app).publicKeys
        #expect(Data(SHA256.hash(data: recovery.agreement + recovery.mldsa + recovery.p256)).hex == Fixed.recoveryKeys)
        #expect(confirmationNumber(offer: Data("offer".utf8), request: Data("request".utf8)) == Fixed.confirmation)
    }

    /// The bytes DeviceSync's object format was fixed with still open.
    @Test func anObjectSealedOnceStillOpens() throws {
        let vault = "00000000-0000-4000-8000-000000000000"
        let sealer = Sealer(vault: vault, current: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let object = try #require(Data(hex: Fixed.sealed))
        #expect(try sealer.open(object, name: "details/1", padded: false) == Data("hello".utf8))
    }

    @Test func confirmationNumbersHaveSixDigits() {
        let number = confirmationNumber(offer: Data("offer".utf8), request: Data("request".utf8))
        #expect(number.count == 6)
        #expect(number.allSatisfy { $0.isNumber })
        #expect(number == confirmationNumber(offer: Data("offer".utf8), request: Data("request".utf8)))
    }
}

