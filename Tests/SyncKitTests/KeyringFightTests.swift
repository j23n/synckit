import Crypto
import Foundation
import Testing
@testable import SyncKit

/// Devices that remove each other, and what a stolen one can do about its own
/// removal.
@Suite struct KeyringFightTests {
    private func added(_ vault: TestVault, _ body: () async throws -> Void) async throws -> Set<String> {
        let before = Set(vault.store.all.keys)
        try await body()
        return Set(vault.store.all.keys).subtracting(before)
    }

    private func sign(_ payload: Keyring.Payload, _ keys: PrivateKeys) throws -> Keyring.Checked {
        let bytes = try Wire.encode(payload)
        return try Keyring.decode(Wire.encode(Keyring.Signed(payload: bytes, signatures: keys.sign(Keyring.message(bytes)), recoveryProof: nil)))
    }

    /// Removed, and everyone knows. A helper that it adds in a void version
    /// claims to know the vault key.
    @Test func aRemovedDevicesHelperChangesNoKey() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2]
        let thief = try await Thief(devices[1], vault)
        try await mac.engine.remove(thief.id)
        for _ in 0..<3 { try await vault.settle([mac, pad]); vault.clock.advance(days: 1.5) }
        let helperKeys = try PrivateKeys.generate(enclave: false), helper = helperKeys.id
        let first = try thief.ring.child(signer: thief.id, keys: thief.keys, now: vault.clock.now) { payload, _ in
            payload.devices.append(.init(id: helper, keys: helperKeys.publicKeys, addedAt: vault.clock.now))
        }
        try await thief.store.create(first.name, first.object)
        try await vault.settle([mac, pad])
        let versions = vault.store.names("keys").count
        for _ in 0..<6 {
            // The followed version's key ID is in plain view.
            var payload = first.payload
            payload.version += 1
            payload.parent = first.id
            payload.signer = helper
            payload.createdAt = vault.clock.now
            payload.earlier = [.init(keyID: try #require(await mac.engine.keyring).payload.keyID, key: Data(count: 60))]
            let claim = try sign(payload, helperKeys)
            #expect(Keyring.isValidChild(claim, of: first.checked))
            try await thief.store.create(claim.name, claim.object)
            try await vault.settle([mac, pad])
            vault.clock.advance(days: 0.1)
        }
        #expect(vault.store.names("keys").count == versions + 6)
    }

    /// The old code leaked and was changed. Whoever has it makes a device ask
    /// about the others again and again.
    @Test func aReplacedCodeCantAskWithoutEnd() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad"), mac = devices[0], pad = devices[1], macID = await mac.id
        let before = try #require(await mac.engine.keyring), leaked = try vault.code.keys(app: testApp.id)
        try await mac.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        for _ in 0..<3 { try await vault.settle(devices); vault.clock.advance(days: 1.5) }
        var asked = 0
        for _ in 0..<5 {
            let forged = try before.child(signer: Keyring.recoveryID, keys: leaked, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in
                SyncEngine.remove(macID, 0, &payload)
            }
            try await VaultStore(base: vault.store, vault: before.vault).create(forged.name, forged.object)
            if try await pad.sync().heldFor == [macID] { asked += 1; try await pad.engine.trust(macID) }
        }
        #expect(asked <= 1)
    }

    /// The stolen iPhone writes a second log with a number that everyone has
    /// read, and claims to have read logs that the others never wrote.
    @Test func startingOverDoesntStopARemoval() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        try await phone.set("person:ada", "x", "1")
        try await vault.settle(devices)
        let thief = try await Thief(phone, vault), macID = await mac.id, padID = await pad.id
        let last = try #require(await phone.engine.state.applied[thief.id])
        try await thief.write("log/\(thief.id)/\(last)/\(UUID().uuidString.lowercased())", LogBody(after: [:], operations: []))
        try await thief.write("seen/\(thief.id)/999", SeenBody(applied: [macID: 1000, padID: 1000], keyring: thief.ring.id, at: vault.clock.now, formats: [1]))
        for _ in 0..<6 {
            for device in [mac, pad] {
                _ = try? await device.engine.remove(thief.id)
            }
            vault.clock.advance(days: 1)
        }
        #expect(await !mac.engine.devices().contains { $0.name == "iPhone" })
    }

    /// The iPhone is lost, and only the store has its last edit. The Mac went
    /// back to a backup and waits for one of the iPad's logs when the person
    /// removes the iPhone.
    @Test func removingWhileStartingOverLosesNoEdit() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        try await phone.set("note:hello", "phone", "1")
        let last = try await added(vault) { try await phone.sync() }
        vault.store.hide { last.contains($0) }
        try await pad.set("person:ada", "pad", "1")
        let late = try await added(vault) { try await pad.sync() }
        try await mac.sync()
        let backup = try await mac.backup()
        try await mac.set("person:ada", "mac", "1")
        try await mac.sync()
        try await mac.restore(backup)
        vault.store.hide { late.contains($0) }
        #expect(try await mac.sync().isWaiting)
        try await mac.engine.remove(await phone.id)
        #expect(await !mac.engine.devices().contains { $0.name == "iPhone" })
        vault.store.hide()
        for _ in 0..<4 { try await vault.settle([mac, pad]); vault.clock.advance(days: 1) }
        #expect(try await pad.value("note:hello", "phone") == "1")
        #expect(try await pad.value("person:ada", "mac") == "1")
        try await expectSame([mac, pad])
    }

    /// The iPad had followed the iPhone's removal of the Mac when it learned
    /// of the Mac's removal of the iPhone.
    @Test func aThirdDeviceSettlesAFightItFollowed() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let first = try await added(vault) { try await mac.engine.remove(await phone.id) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        try await pad.sync()
        vault.store.hide()
        #expect(try await pad.sync().heldFor == [await phone.id])
        try await pad.engine.remove(await phone.id)
        for _ in 0..<6 {
            for device in [mac, pad] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
            vault.clock.advance(days: 1.5)
        }
        try await expectSame([mac, pad])
        for device in [mac, pad] { #expect(Set(await device.engine.devices().map(\.name)) == ["Mac", "iPad"]) }
    }

    /// The folder went back to before the device was in the vault.
    @Test(arguments: [false, true]) func aFolderFromBeforeItJoined(recovers: Bool) async throws {
        let vault = TestVault(), mac = try await vault.first(), phone = try vault.device("iPhone")
        let backup = try await phone.backup()
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        try await phone.restore(backup)
        if recovers { try await phone.engine.recover(with: vault.code, keeping: [await mac.id], keepingEdits: true) } else {
            try await vault.pair(phone, via: mac, keepingEdits: true)
        }
        try await vault.settle([mac, phone])
        try await expectSame([mac, phone])
    }

    /// The Mac and the iPad both remove the stolen iPhone, while the iPad adds
    /// a new device. The iPhone then "removes" everyone.
    @Test(arguments: [false, true]) func aVoidRemovalKeepsNoKeyFromANewDevice(thiefActs: Bool) async throws {
        for _ in 0..<12 {
            let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
            let parent = try #require(await mac.engine.keyring).id
            let new = try vault.device("New")
            var thief: Thief?
            let late = try await added(vault) {
                try await vault.pair(new, via: pad)
                try await phone.sync()
                thief = try await Thief(phone, vault)
                try await pad.engine.remove(await phone.id)
                try await vault.settle([pad, new])
            }
            vault.store.hide { late.contains($0) }
            try await mac.engine.remove(await phone.id)
            try await mac.set("person:ada", "note", "Under the key that lost")
            try await mac.sync()
            let lost = try #require(await mac.engine.keyring)
            let versions = try await pad.engine.main.keyrings(lost.vault).values.map(Keyring.decode)
            let winner = try #require(versions.first { $0.payload.parent == parent })
            guard winner.id.hex < lost.id.hex else { continue }
            if thiefActs {
                let forged = try #require(thief).ring.child(signer: thief!.id, keys: thief!.keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in
                    thief!.removeOthers(&payload)
                }
                try await thief!.store.create(forged.name, forged.object)
            }
            vault.store.hide()
            for _ in 0..<4 {
                for device in [mac, pad, new] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
                vault.clock.advance(days: 1.5)
            }
            try await new.set("person:ada", "fromNew", "x")
            try await vault.settle([mac, pad, new])
            #expect(try await mac.value("person:ada", "fromNew") == "x")
            try await expectSame([mac, pad, new])
            return
        }
    }

    /// The same, again and again. The apps sync in the background, and once a
    /// day the person tries to remove the iPhone.
    @Test func aStolenDeviceCantStayForAMonth() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2]
        let thief = try await Thief(devices[1], vault), listed = thief.id
        var stolen = thief.id, keys = thief.keys, out: Int?, claimed: Set<String> = []
        func ring() async throws -> Keyring {
            try Keyring.open(#require(await mac.engine.keyring).checked, reader: stolen, keys: keys)
        }
        func write(_ name: String, _ body: some Encodable) async throws {
            let ring = try await ring()
            let sealed = try ring.sealer.seal(Wire.encode(Envelope(keyring: ring.id, body: Wire.compress(Wire.encode(body)))), name: name)
            try await thief.store.create(name, SignedObject.sign(sealed, name: name, vault: ring.vault, keys: keys))
        }
        func random() -> String { UUID().uuidString.lowercased() }
        for day in 0..<30 where out == nil {
            let current = Set([await mac.id, await pad.id])
            if current != claimed {
                claimed = current
                // Its log is spent, so it takes a new ID, as a device does that starts over.
                let new = try PrivateKeys.generate(enclave: false), old = stolen
                let next = try await ring().child(signer: old, keys: keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, details in
                    SyncEngine.remove(old, 0, &payload)
                    payload.devices.append(.init(id: new.id, keys: new.publicKeys, addedAt: vault.clock.now))
                    details[new.id] = details[old]
                }
                try await thief.store.create(next.name, next.object)
                (stolen, keys) = (new.id, new)
                for device in [mac, pad] { _ = try? await device.engine.sync() }
                try await write("log/\(stolen)/1/\(random())", LogBody(after: [:], operations: []))
                for device in [mac, pad] { _ = try? await device.engine.sync() }
                try await write("log/\(stolen)/1/\(random())", LogBody(after: [:], operations: []))
                try await write("seen/\(stolen)/1", SeenBody(applied: Dictionary(uniqueKeysWithValues: current.map { ($0, 100_000) }), keyring: next.id, at: vault.clock.now, formats: [1]))
            }
            for device in [mac, pad] where out == nil {
                do { try await device.engine.remove(day == 0 ? listed : stolen); out = day } catch {}
            }
            for _ in 0..<4 { vault.clock.advance(days: 0.25); for device in [mac, pad] { _ = try? await device.engine.sync() } }
        }
        #expect(out == 0, "out on day \(out ?? -1)")
    }

    /// As above, and then the person writes on the Mac.
    @Test func aFightTheThirdDeviceFollowedLeavesNobodyStuck() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let first = try await added(vault) { try await mac.engine.remove(await phone.id) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        try await pad.sync()
        vault.store.hide()
        try await pad.sync()
        try await pad.engine.remove(await phone.id)
        try await pad.sync()
        try await mac.set("person:ada", "fromMac", "x")
        for _ in 0..<3 { try await mac.sync(); try await pad.sync(); vault.clock.advance(days: 2) }
        #expect(try await pad.value("person:ada", "fromMac") == "x")
    }

    /// A second try after the folder went back works.
    @Test(arguments: [false, true]) func aFolderFromBeforeItJoinedSecondTry(recovers: Bool) async throws {
        let vault = TestVault(), mac = try await vault.first(), phone = try vault.device("iPhone")
        let backup = try await phone.backup()
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        try await phone.restore(backup)
        if recovers {
            _ = try? await phone.engine.recover(with: vault.code, keeping: [await mac.id], keepingEdits: true)
            try await phone.engine.recover(with: vault.code, keeping: [await mac.id], keepingEdits: true) } else {
            _ = try? await vault.pair(phone, via: mac, keepingEdits: true)
            await phone.engine.cancelJoining()
            try await vault.pair(phone, via: mac, keepingEdits: true)
        }
        try await vault.settle([mac, phone])
        try await expectSame([mac, phone])
    }

    /// The code was changed on the Mac and the iPad at once. The Mac removed
    /// the iPhone, and the iPad's person lets it stay.
    @Test func twoCodesDontFeedEachOther() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2], known = Set(vault.store.all.keys)
        try await mac.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        try await mac.engine.remove(await phone.id)
        vault.store.hide { !known.contains($0) }
        try await pad.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        vault.store.hide()
        var counts: [Int] = []
        for _ in 0..<12 {
            for device in [mac, pad] {
                for id in try await device.sync().heldFor { try await device.engine.trust(id) }
            }
            counts.append(vault.store.names("keys").count)
            vault.clock.advance(days: 1.5)
        }
        #expect(counts[5] == counts[11])
    }

    /// The Mac removes the iPhone, which removed the iPad and then the Mac. The
    /// Mini followed the first of these, and its person removes the iPhone
    /// there. On the Mac, the person says that the iPad stays.
    @Test func twoSidesDontWriteVersionsForever() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini"), mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3]
        let stolen = await phone.id
        let first = try await added(vault) { try await mac.engine.remove(stolen) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await pad.id)
        try await mini.sync()
        try await phone.engine.remove(await mac.id)
        vault.store.hide()
        var counts: [Int] = []
        for _ in 0..<20 {
            for device in [mac, pad, mini] {
                // What the README tells the person to do.
                for id in try await device.sync().heldFor { if id == stolen { try await device.engine.remove(id) } else { try await device.engine.trust(id) } }
            }
            counts.append(vault.store.names("keys").count)
            vault.clock.advance(days: 1.5)
        }
        #expect(counts[9] == counts[19], "\(counts)")
        for device in [mac, pad, mini] { #expect(await device.engine.devices().count == 3, "\(device.name)") }
    }

    /// The same, when the Mini's removal goes next to the version that the
    /// iPhone signed, and not on top of it.
    @Test func aRemovalNextToTheFightSettlesIt() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini"), mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3]
        let stolen = await phone.id, miniID = await mini.id, before = try #require(await mini.engine.keyring), keys = try #require(await mini.engine.keys)
        let first = try await added(vault) { try await mac.engine.remove(stolen) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await pad.id)
        try await mini.sync()
        try await phone.engine.remove(await mac.id)
        vault.store.hide()
        let removal = try before.child(signer: miniID, keys: keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in SyncEngine.remove(stolen, 0, &payload) }
        try await VaultStore(base: vault.store, vault: before.vault).create(removal.name, removal.object)
        for _ in 0..<6 {
            for device in [mac, pad, mini] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
            vault.clock.advance(days: 1.5)
        }
        for device in [mac, pad, mini] {
            #expect(try await !device.sync().isKeyringDisputed)
            #expect(await Set(device.engine.devices().map(\.name)) == ["Mac", "iPad", "Mini"], "\(device.name)")
        }
    }

    /// The iPad comes back when the others are apart. It can't read what the
    /// Mini wrote on its side, but its person can still remove the iPhone.
    @Test func whoWaitsForAnotherCanStillRemoveTheThief() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini"), mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3]
        let thief = try await Thief(phone, vault), padID = await pad.id, macID = await mac.id
        let first = try await added(vault) { try await mac.engine.remove(thief.id) }
        vault.store.hide { first.contains($0) }
        let one = try thief.ring.child(signer: thief.id, keys: thief.keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in SyncEngine.remove(padID, 0, &payload) }
        try await thief.store.create(one.name, one.object)
        try await mini.set("person:ada", "note", "x")
        try await mini.sync()
        let two = try one.child(signer: thief.id, keys: thief.keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in SyncEngine.remove(macID, 0, &payload) }
        try await thief.store.create(two.name, two.object)
        vault.store.hide()
        for _ in 0..<5 {
            #expect(try await pad.sync().heldFor.contains(thief.id))
            vault.clock.advance(days: 2)
        }
        try await pad.engine.remove(thief.id)
        #expect(await !pad.engine.devices().contains { $0.id == thief.id })
    }

    /// The Mac adds the Mini, which loses to the iPad's change, and goes back
    /// to a backup from before. It has a new ID, but it's still the Mac.
    @Test func whoeverTookANewIDStillSpeaksForItsAddition() async throws {
        for _ in 0..<30 { try check() }
    }

    private func check() throws {
        func version(on parent: Keyring.Checked?, by signer: String, _ change: (inout Keyring.Payload) -> Void) -> Keyring.Checked {
            let keys = PublicKeys(agreement: Data("code".utf8), mldsa: Data(), p256: Data())
            var payload = parent?.payload ?? Keyring.Payload(format: 1, app: "", vault: "", version: 0, parent: Data(), signer: "", createdAt: Date(timeIntervalSince1970: 0),
                                                             devices: [], removed: [], recovery: keys, keyID: Data(), vaultKeys: [], earlier: [], details: Data())
            payload.version += 1; payload.parent = parent?.id ?? Data(); payload.signer = signer
            change(&payload)
            return .init(payload: payload, signed: .init(payload: Data(UUID().uuidString.utf8), signatures: .init(mldsa: Data(), p256: Data())), object: Data())
        }
        func entry(_ id: String) -> Keyring.Device { .init(id: id, keys: PublicKeys(agreement: Data(id.utf8), mldsa: Data(), p256: Data()), addedAt: Date(timeIntervalSince1970: 0)) }
        let first = version(on: nil, by: "mac") { $0.devices = ["mac", "ipad"].map(entry) }
        let add = version(on: first, by: "mac") { $0.devices.append(entry("mini")) }
        let other = version(on: first, by: "ipad") { $0.devices.append(entry("new")) }
        let again = version(on: other, by: "mac") { SyncEngine.remove("mac", 0, &$0); $0.devices.append(entry("mac2")) }
        // Another device made the iPad's side win.
        let tree = KeyringTree([first, other, again, add].sorted { $0.version < $1.version }, acks: [:])
        guard case .follow(let choice)? = tree.outcome(following: again.id) else { Issue.record("stalemate"); return }
        guard choice.version.id == again.id else { return } // The addition won.
        #expect(choice.lostAdditions.map(\.device.id) == ["mini"])
    }
}
