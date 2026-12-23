import Crypto
import Foundation
import Testing
@testable import SyncKit

/// A device of a vault whose owner lost it: someone else has its keys and
/// writes to the store.
struct Thief {
    let id: String
    let keys: PrivateKeys
    let ring: Keyring
    let store: VaultStore

    init(_ device: TestDevice, _ vault: TestVault) async throws {
        id = await device.id
        keys = try #require(await device.engine.keys)
        ring = try #require(await device.engine.keyring)
        store = VaultStore(base: vault.store, vault: ring.vault)
    }

    /// - Parameter keys: those of another device that the thief added.
    func write(_ name: String, _ body: some Encodable, namingKeyring named: Data? = nil, keys: PrivateKeys? = nil) async throws {
        let body = try Wire.compress(Wire.encode(body)), named = named ?? ring.id
        let sealed = try ring.sealer.seal(Wire.encode(Envelope(keyring: named, body: body)), name: name)
        try await store.create(name, SignedObject.sign(sealed, name: name, vault: ring.vault, keys: keys ?? self.keys))
    }

    /// Signs any version, valid or not.
    func sign(_ payload: Keyring.Payload) throws -> Keyring.Checked {
        let bytes = try Wire.encode(payload)
        return try Keyring.decode(Wire.encode(Keyring.Signed(payload: bytes, signatures: keys.sign(Keyring.message(bytes)), recoveryProof: nil)))
    }

    /// The payload of a child of the version it had, to change at will.
    var next: Keyring.Payload {
        var payload = ring.payload
        payload.version += 1
        payload.parent = ring.id
        payload.signer = id
        return payload
    }

    /// Takes the ID of `newKeys`, as a device does that starts over.
    func takingNewID(_ newKeys: PrivateKeys) throws -> Keyring {
        let new = newKeys.id
        return try ring.child(signer: id, keys: keys, now: Date(timeIntervalSince1970: 0), newKey: SymmetricKey(size: .bits256)) { payload, details in
            SyncEngine.remove(id, 1, &payload)
            payload.devices.append(.init(id: new, keys: newKeys.publicKeys, addedAt: Date(timeIntervalSince1970: 0)))
            details[new] = details[id]
        }
    }

    /// The version of the vault this thief's device could open.
    func version(_ number: Int, of device: TestDevice) async throws -> Keyring {
        let versions = try await device.engine.main.keyrings(ring.vault).values.map(Keyring.decode)
        return try Keyring.open(#require(versions.first { $0.version == number }), reader: id, keys: keys)
    }

    /// A child of `parent` with an ID before `other`'s, as many tries as it
    /// takes.
    func sibling(of other: Data, after parent: Keyring, newKey: Bool = true, _ change: (inout Keyring.Payload) -> Void) throws -> Keyring {
        for attempt in 1... {
            let version = try parent.child(signer: id, keys: keys, now: Date(timeIntervalSince1970: Double(attempt)),
                                           newKey: newKey ? SymmetricKey(size: .bits256) : nil) { payload, _ in change(&payload) }
            if version.id.hex < other.hex { return version }
        }
        throw SyncError.incomplete
    }

    /// Removes everyone else.
    func removeOthers(_ payload: inout Keyring.Payload, adding others: [Keyring.Device] = []) {
        for device in payload.devices where device.id != id { payload.removed.append(.init(id: device.id, keys: device.keys, lastLog: 0)) }
        payload.devices = payload.devices.filter { $0.id == id } + others
    }
}

@Suite struct HostileTests {
    /// The device that set the vault up is stolen, and removed. It signed the
    /// version that added the other one, and now writes another next to it.
    @Test(arguments: [false, true]) func aRemovedDeviceCantTakeTheVaultBack(withHelper: Bool) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], thief = try await Thief(mac, vault)
        try await phone.engine.remove(thief.id)
        let first = try await thief.version(1, of: phone), second = try await thief.version(2, of: phone)
        let phoneEntry = try #require(second.devices.first { $0.id != thief.id })
        // With a helper's device, which then removes the thief's own, both
        // sides look alike.
        let helperKeys = try PrivateKeys.generate(enclave: false), helper = helperKeys.id
        var forged = try thief.sibling(of: second.id, after: first) { payload in
            payload.devices.append(phoneEntry)
            if withHelper { payload.devices.append(.init(id: helper, keys: helperKeys.publicKeys, addedAt: Date())) }
        }
        try await thief.store.create(forged.name, forged.object)
        if withHelper {
            forged = try forged.child(signer: helper, keys: helperKeys, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, details in
                SyncEngine.remove(thief.id, 0, &payload)
            }
            try await thief.store.create(forged.name, forged.object)
        }
        try await phone.set("person:ada", "secret", "After the removal")
        let report = try await phone.sync()
        #expect(report.isKeyringDisputed == withHelper)
        #expect(await phone.engine.devices().map(\.name) == ["iPhone"])
        // Nothing written since opens with a key the thief has.
        for (name, object) in vault.store.all where name.hasPrefix("log/") && name.contains(phoneEntry.id) {
            let inner = "log/" + name.split(separator: "/").dropFirst(2).joined(separator: "/")
            if inner.hasPrefix("log/\(phoneEntry.id)/1/") { continue }
            #expect(throws: (any Error).self) { try thief.ring.sealer.open(object.dropLast(3309 + 64), name: inner) }
            #expect(throws: (any Error).self) { try forged.sealer.open(object.dropLast(3309 + 64), name: inner) }
        }
        // And a new device joins the right side.
        let pad = try vault.device("iPad")
        try await vault.pair(pad, via: phone)
        try await expectSame([phone, pad])
        #expect(try await pad.value("person:ada", "secret") == "After the removal")
        // The code settles it for good. Where the sides look alike, it keeps
        // only devices that both have.
        let padID = await pad.id
        if withHelper {
            await #expect(throws: SyncError.notOnEverySide(padID)) { try await phone.engine.recover(with: vault.code, keeping: [padID], keepingEdits: false) }
        }
        try await phone.engine.recover(with: vault.code, keeping: withHelper ? [] : [padID], keepingEdits: false)
        #expect(try await phone.sync().isKeyringDisputed == false)
        let other = withHelper ? try vault.device("iPad again") : pad
        if withHelper { try await vault.pair(other, via: phone) }
        try await vault.settle([other, phone])
        try await expectSame([phone, other])
    }

    /// Prepared with a version of its own before it's removed.
    @Test func recoveringRemovesADeviceForGood() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], thief = try await Thief(devices[1], vault)
        let harmless = try thief.ring.child(signer: thief.id, keys: thief.keys, now: Date()) { _, _ in }
        try await thief.store.create(harmless.name, harmless.object)
        try await mac.sync()
        try await mac.engine.recover(with: vault.code, keepingEdits: false)
        let forged = try thief.sibling(of: harmless.id, after: thief.ring) { thief.removeOthers(&$0) }
        try await thief.store.create(forged.name, forged.object)
        try await mac.set("person:ada", "name", "Still mine")
        #expect(try await mac.sync().isKeyringDisputed == false)
        #expect(await mac.engine.devices().map(\.name) == ["Mac"])
        let fresh = try vault.device("New")
        try await fresh.engine.recover(with: vault.code, keepingEdits: false)
        #expect(try await fresh.value("person:ada", "name") == "Still mine")
    }

    /// The old recovery code leaked, and was changed.
    @Test func anOldRecoveryCodeIsWorthNothing() async throws {
        let vault = TestVault(), new = RecoveryCode()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0]
        let before = try #require(await mac.engine.keyring), old = try vault.code.keys(app: testApp.id)
        try await mac.engine.changeRecoveryCode(from: vault.code, to: new)
        let changed = try #require(await mac.engine.keyring)
        #expect(try await devices[1].sync().recoveryCodeChanged)
        #expect(try await devices[1].sync().recoveryCodeChanged == false)
        let evilKeys = try PrivateKeys.generate(enclave: false), evil = evilKeys.id
        for attempt in 1...20 {
            let forged = try before.child(signer: Keyring.recoveryID, keys: old, now: Date(timeIntervalSince1970: Double(attempt)),
                                          newKey: SymmetricKey(size: .bits256)) { payload, _ in
                payload.devices.append(.init(id: evil, keys: evilKeys.publicKeys, addedAt: Date()))
            }
            guard forged.id.hex < changed.id.hex || attempt == 20 else { continue }
            #expect(Keyring.isValidChild(forged.checked, of: before.checked))
            try await VaultStore(base: vault.store, vault: before.vault).create(forged.name, forged.object)
            break
        }
        for device in devices {
            try await device.sync()
            #expect(await device.engine.devices().count == 2)
        }
        let fresh = try vault.device("New")
        await #expect(throws: SyncError.wrongCode) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        try await fresh.engine.recover(with: new, keepingEdits: false)
    }

    /// The Mac removes the iPhone and changes the code; the iPhone removes
    /// the Mac.
    @Test func theCodeSettlesAFightThatChangedIt() async throws {
        let vault = TestVault(), new = RecoveryCode()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], thief = try await Thief(devices[1], vault)
        try await mac.engine.remove(thief.id)
        try await mac.engine.changeRecoveryCode(from: vault.code, to: new)
        try await mac.set("person:ada", "name", "Newest")
        let forged = try thief.ring.child(signer: thief.id, keys: thief.keys, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, _ in
            thief.removeOthers(&payload)
        }
        try await thief.store.create(forged.name, forged.object)
        #expect(try await mac.sync().isKeyringDisputed == false)
        let fresh = try vault.device("New")
        try await fresh.engine.recover(with: new, keepingEdits: false)
        #expect(try await fresh.value("person:ada", "name") == "Newest")
    }

    /// Without the code, a device stays with the side it's on.
    @Test func aFightLeavesEachWithItsOwn() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], thief = try await Thief(devices[1], vault)
        try await mac.engine.remove(thief.id)
        let forged = try thief.ring.child(signer: thief.id, keys: thief.keys, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, _ in
            thief.removeOthers(&payload)
        }
        try await thief.store.create(forged.name, forged.object)
        try await mac.set("person:ada", "name", "Newest")
        let report = try await mac.sync()
        #expect(report.isKeyringDisputed)
        #expect(report.uploaded > 0)
        let fresh = try vault.device("New")
        await #expect(throws: SyncError.keyringStalemate) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        try await mac.engine.recover(with: vault.code, keepingEdits: false)
        try await fresh.engine.recover(with: vault.code, keepingEdits: false)
        #expect(try await fresh.value("person:ada", "name") == "Newest")
    }

    enum Trick: CaseIterable { case newerFormat, noKeyForRecovery, wrongKeyForRecovery, someoneElsesSignature }

    /// Versions meant to keep the recovery code out.
    @Test(arguments: Trick.allCases) func nothingKeepsTheCodeOut(trick: Trick) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], thief = try await Thief(devices[1], vault)
        var payload = thief.ring.payload, signer = thief.id
        payload.version += 1
        payload.parent = thief.ring.id
        payload.signer = thief.id
        switch trick {
        case .newerFormat: payload.format = 99
        case .noKeyForRecovery: payload.vaultKeys.removeAll { $0.recipient == Keyring.recoveryID }
        case .wrongKeyForRecovery:
            let index = try #require(payload.vaultKeys.firstIndex { $0.recipient == Keyring.recoveryID })
            payload.vaultKeys[index].key.ciphertext[0] ^= 1
        case .someoneElsesSignature:
            signer = await mac.id
            payload.signer = signer
        }
        let bytes = try Wire.encode(payload)
        let object = try Wire.encode(Keyring.Signed(payload: bytes, signatures: thief.keys.sign(Keyring.message(bytes)), recoveryProof: nil))
        let checked = try Keyring.decode(object)
        let isValid = trick == .newerFormat || trick == .wrongKeyForRecovery
        #expect(Keyring.isValidChild(checked, of: thief.ring.checked) == isValid)
        try await thief.store.create(checked.name, object)
        let fresh = try vault.device("New")
        if trick == .newerFormat {
            await #expect(throws: SyncError.needsNewerApp) { try await mac.sync() }
            await #expect(throws: SyncError.needsNewerApp) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        }
        // It might be the Mac's, damaged.
        var side: String?
        if trick == .someoneElsesSignature {
            await #expect(throws: SyncError.keyringIncomplete) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
            let sides = try await fresh.engine.keyringSides(with: vault.code)
            #expect(sides.count == 1)
            side = sides.first?.id
        }
        try await fresh.engine.recover(with: vault.code, keepingEdits: false, side: side, acceptingLosses: trick == .newerFormat)
        #expect(try await fresh.value("person:ada", "name") == "Ada")
        #expect(await fresh.engine.devices().count == 1)
        await #expect(throws: SyncError.removed) { try await mac.sync() }
    }

    /// It says it follows a keyring version nobody has: everyone waits, but
    /// it can be removed.
    @Test func aDeviceThatHoldsEveryoneUpCanBeRemoved() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2], thief = try await Thief(devices[1], vault)
        let marker = SeenBody(applied: [:], keyring: thief.ring.id, at: Date(), formats: [1])
        try await thief.write("seen/\(thief.id)/999", marker, namingKeyring: Data(repeating: 9, count: 32))
        try await mac.set("person:ada", "name", "Newest")
        #expect(try await mac.sync().waitingFor == [thief.id])
        try await mac.engine.remove(thief.id)
        try await vault.settle([mac, pad])
        #expect(try await mac.sync().waitingFor.isEmpty)
        #expect(try await pad.value("person:ada", "name") == "Newest")
        try await expectSame([mac, pad])
    }

    /// Numbers that would overflow are refused.
    @Test func hugeNumbersCrashNobody() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], thief = try await Thief(devices[1], vault)
        let random = UUID().uuidString.lowercased()
        let covers: [[String: Int]] = [["a": .max, "b": 1], ["a": -5], ["a": .max / 2]]
        for (number, covers) in covers.enumerated() {
            let name = "snap/\(thief.id)/\(random.dropLast())\(number)/index"
            try await thief.write(name, SnapshotIndex(covers: covers, tags: [:], at: Date(), parts: number == 0 ? .max : 0, dropped: [], erased: Data()))
        }
        try await thief.write("seen/\(thief.id)/999", SeenBody(applied: ["a": .max, "b": .min], keyring: thief.ring.id, at: Date(), formats: [1]))
        try await thief.write("log/\(thief.id)/\((await devices[1].engine.state.applied[thief.id] ?? 0) + 1)/\(random)", LogBody(after: ["a": .min], operations: []))
        #expect(try await mac.sync().rejected.count == 5)
        try await mac.engine.remove(thief.id)
        let fresh = try vault.device("New")
        try await fresh.engine.recover(with: vault.code, keepingEdits: false)
        #expect(try await fresh.value("person:ada", "name") == "Ada")
    }
}

/// Whoever can write to the store puts things there under a device's names.
@Suite struct JunkTests {
    enum Junk: CaseIterable {
        case noise, moved, byAnother

        /// Something for `name` that its device didn't sign.
        func object(_ name: String, _ vault: TestVault, by other: TestDevice) async throws -> Data {
            switch self {
            case .noise: Data([1, 2, 3])
            // A real object of the same device under another name.
            case .moved: try #require(vault.store.all.first { $0.key.hasPrefix("log/") && $0.key.contains(name.dropFirst(4).prefix(37)) }).value
            case .byAnother: try await other.engine.seal(Data("junk".utf8), name: name)
            }
        }
    }

    /// A second log with a number that's in use, and one ahead.
    @Test(arguments: Junk.allCases) func junkLogsChangeNothing(_ junk: Junk) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], id = await mac.id
        let root = try #require(await mac.engine.state.vault)
        try await mac.set("person:ada", "a", "1")
        try await mac.sync()
        let last = try #require(await mac.engine.state.applied[id])
        var names: [String] = []
        for number in [last, last + 1, last + 5] {
            let name = "log/\(id)/\(number)/\(UUID().uuidString.lowercased())"
            names.append("log/\(root)/" + name.dropFirst(4))
            vault.store.all[names.last!] = try await junk.object(name, vault, by: phone)
        }
        #expect(try await phone.sync().rejected.isEmpty == false)
        #expect(try await phone.value("person:ada", "a") == "1")
        for round in 2..<5 {
            try await mac.set("person:ada", "a", "\(round)")
            try await vault.settle(devices)
            #expect(try await phone.value("person:ada", "a") == "\(round)")
        }
        #expect(await mac.id == id)
        try await expectSame(devices)

        // A device that did go back still starts over, and reads its own logs.
        let backup = try await mac.backup()
        try await mac.set("person:ada", "b", "Before")
        try await mac.sync()
        try await mac.restore(backup)
        try await mac.set("person:ada", "c", "After")
        try await vault.settle(devices)
        #expect(await mac.id != id)
        #expect(try await phone.value("person:ada", "b") == "Before")
        #expect(try await phone.value("person:ada", "c") == "After")
        try await expectSame(devices)
    }

    /// Under the names a device is about to write, and far ahead of them.
    @Test(arguments: [Junk.noise, .byAnother]) func junkMarkersChangeNothing(_ junk: Junk) async throws {
        let vault = TestVault(), photo = try #require(EntityID.random(kind: "photo"))
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], id = await mac.id
        let root = try #require(await mac.engine.state.vault), next = await mac.engine.state.seenNumber + 1
        for number in [next, next + 1, next + 1000] {
            vault.store.all["seen/\(root)/\(id)/\(number)"] = try await junk.object("seen/\(id)/\(number)", vault, by: phone)
        }
        try await mac.set(photo.description, "place", "Private")
        try await vault.settle(devices)
        #expect(await mac.id == id)
        // Erasing needs the marker of every device.
        try await phone.engine.delete(photo)
        try await vault.settle(devices, rounds: 4)
        #expect(try await phone.engine.main.isErased(photo))
        #expect(try await mac.engine.main.isErased(photo))
        try await expectSame(devices)
    }

    /// Under this device's next name, sealed with a key it doesn't know. If
    /// it signed that, its database went back, and otherwise it's junk.
    @Test(arguments: [false, true]) func whatNamesAnUnknownKeyCountsOnlyWhenSigned(isSigned: Bool) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], id = await mac.id, keys = try #require(await mac.engine.keys)
        let root = try #require(await mac.engine.state.vault), last = try #require(await mac.engine.state.applied[id])
        let random = UUID().uuidString.lowercased(), stranger = Sealer(vault: root, current: .init(size: .bits256))
        let name = "log/\(id)/\(last + 1)/\(random)", sealed = try stranger.seal(Data("junk".utf8), name: name)
        vault.store.all["log/\(root)/\(id)/\(last + 1)/\(random)"] = isSigned ? try SignedObject.sign(sealed, name: name, vault: root, keys: keys) : sealed
        try await mac.set("person:ada", "a", "1")
        try await vault.settle(devices)
        #expect((await mac.id != id) == isSigned)
        #expect(try await devices[1].value("person:ada", "a") == "1")
        try await expectSame(devices)
    }
}
