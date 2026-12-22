import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// The names that `body` adds to the store.
private func added(_ vault: TestVault, _ body: () async throws -> Void) async throws -> Set<String> {
    let before = Set(vault.store.all.keys)
    try await body()
    return Set(vault.store.all.keys).subtracting(before)
}

private func names(_ device: TestDevice) async -> Set<String> { Set(await device.engine.devices().map(\.name)) }

/// Removals and changes of the recovery code that cross.
@Suite struct CrossingTests {
    /// The iPhone is stolen. The person removes it on the iPad and changes the
    /// recovery code on the Mac, whose change shows late.
    @Test(arguments: [0, 20]) func changingTheCodeKeepsARemoval(days: Int) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Studio")
        let mac = devices[0], phone = devices[1], pad = devices[2], studio = devices[3], stolen = await phone.id
        let late = try await added(vault) { try await mac.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode()) }
        vault.store.hide { late.contains($0) }
        try await pad.engine.remove(stolen)
        for _ in 0..<days {
            vault.clock.advance(days: 1)
            try await vault.settle([pad, studio], rounds: 1)
        }
        vault.store.hide()
        for _ in 0..<4 {
            try await vault.settle([mac, pad, studio], rounds: 1)
            vault.clock.advance(days: 1.5)
        }
        for device in [mac, pad, studio] { #expect(await names(device) == ["Mac", "iPad", "Studio"]) }
        try await pad.set("person:ada", "secret", "After the removal")
        try await vault.settle([pad, mac, studio])
        _ = try? await phone.sync()
        #expect(try await phone.value("person:ada", "secret") == nil)
    }

    /// The Mac added a device at the moment the Studio removed the stolen
    /// iPhone, in a version that wins. The Studio is switched off since.
    @Test func whoeverSeesARemovalThatLostMakesItAgain() async throws {
        for _ in 0..<20 {
            let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Studio")
            let mac = devices[0], phone = devices[1], pad = devices[2], studio = devices[3], new = try vault.device("New")
            let late = try await added(vault) { try await vault.pair(new, via: mac) }
            vault.store.hide { late.contains($0) }
            try await studio.engine.remove(await phone.id)
            vault.store.hide()
            let first = try #require(await mac.engine.keyring), second = try #require(await studio.engine.keyring)
            guard first.id.hex < second.id.hex else { continue }
            try await pad.sync()
            #expect(await names(pad) == ["Mac", "iPad", "Studio", "New"])
            try await pad.set("person:ada", "secret", "After it saw the removal")
            try await pad.sync()
            _ = try? await phone.sync()
            #expect(try await phone.value("person:ada", "secret") == nil)
            return
        }
        Issue.record("the removal always won")
    }

    /// The iPad followed the Mac's removal of the stolen iPhone. At the same
    /// moment the person had removed the Mac on the Studio, which voids that.
    @Test func aDeviceThatReturnsGetsNothingUntilThePersonDecides() async throws {
        let vault = TestVault(), devices = try await vault.devices("Studio", "iPhone", "iPad", "Mac")
        let studio = devices[0], phone = devices[1], pad = devices[2], mac = devices[3], stolen = await phone.id
        let late = try await added(vault) { try await studio.engine.remove(await mac.id) }
        vault.store.hide { late.contains($0) }
        try await mac.engine.remove(stolen)
        try await vault.settle([pad, mac])
        #expect(await names(pad) == ["Studio", "iPad", "Mac"])
        vault.store.hide()
        try await pad.set("person:ada", "secret", "After the removal")
        #expect(try await pad.sync().heldFor == [stolen])
        // It stays so when the app starts again.
        try await pad.restart()
        #expect(try await pad.sync().heldFor == [stolen])
        try await phone.sync()
        #expect(try await phone.value("person:ada", "secret") == nil)

        // Someone else's edits come in meanwhile.
        try await studio.set("person:ada", "note", "From the Studio")
        try await studio.sync()
        try await pad.sync()
        #expect(try await pad.value("person:ada", "note") == "From the Studio")

        try await pad.engine.remove(stolen)
        #expect(try await pad.sync().heldFor.isEmpty)
        try await vault.settle([pad, studio])
        try await expectSame([pad, studio])
        #expect(try await studio.value("person:ada", "secret") == "After the removal")
        _ = try? await phone.sync()
        #expect(try await phone.value("person:ada", "secret") == nil)
    }

    @Test func theDeviceThatReturnsMayStay() async throws {
        let vault = TestVault(), devices = try await vault.devices("Studio", "iPhone", "iPad", "Mac")
        let studio = devices[0], phone = devices[1], pad = devices[2], mac = devices[3], id = await phone.id
        let late = try await added(vault) { try await studio.engine.remove(await mac.id) }
        vault.store.hide { late.contains($0) }
        try await mac.engine.remove(id)
        try await vault.settle([pad, mac])
        vault.store.hide()
        try await pad.set("person:ada", "note", "For all")
        #expect(try await pad.sync().heldFor == [id])
        try await pad.engine.trust(id)
        #expect(try await pad.sync().heldFor.isEmpty)
        try await vault.settle([studio, phone, pad])
        #expect(try await phone.value("person:ada", "note") == "For all")
        try await expectSame([studio, phone, pad])
    }

    /// The stolen iPhone's removal of the Mac reaches the iPad before the
    /// Mac's removal of the iPhone does.
    @Test func whoeverSawTheThiefFirstSendsItNothing() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let stolen = await phone.id, macID = await mac.id
        let late = try await added(vault) { try await mac.engine.remove(stolen) }
        vault.store.hide { late.contains($0) }
        try await phone.engine.remove(macID)
        try await pad.sync()
        #expect(await names(pad) == ["iPhone", "iPad"])
        vault.store.hide()
        try await pad.set("person:ada", "secret", "After it saw the removal")
        let report = try await pad.sync()
        #expect(report.isKeyringDisputed && report.heldFor == [stolen])
        _ = try? await phone.sync()
        #expect(try await phone.value("person:ada", "secret") == nil)
        // The code settles it.
        try await pad.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: true)
        #expect(await names(pad) == ["iPad"])
        #expect(try await pad.value("person:ada", "secret") == "After it saw the removal")
        #expect(try await pad.sync().heldFor.isEmpty)
    }

    /// The Mac and the iPhone each remove the other and change the code.
    /// Nothing can bring those sides together, so each says so until the
    /// person gives the other up.
    @Test func twoCodesAndTwoListsAreReported() async throws {
        let vault = TestVault(), codes = [RecoveryCode(), RecoveryCode()], devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let late = try await added(vault) {
            try await mac.engine.remove(await phone.id)
            try await mac.engine.changeRecoveryCode(from: vault.code, to: codes[0])
        }
        vault.store.hide { late.contains($0) }
        try await phone.engine.remove(await mac.id)
        try await phone.engine.changeRecoveryCode(from: vault.code, to: codes[1])
        try await phone.set("person:zoe", "name", "Zoe")
        try await phone.sync()
        vault.store.hide()
        for _ in 0..<4 {
            #expect(try await mac.sync().isKeyringDisputed)
            vault.clock.advance(days: 8)
        }
        // The iPhone's code still opens its side.
        let fresh = try vault.device("New")
        try await fresh.engine.recover(with: codes[1], keepingEdits: false)
        try await expectSame([fresh, phone])

        try await mac.engine.giveUpOtherSides()
        #expect(try await mac.sync().isKeyringDisputed == false)
        try await mac.restart()
        #expect(try await mac.sync().isKeyringDisputed == false)
    }

    /// A thief makes a side that looks like the person's.
    @Test func recoveringKeepsOnlyDevicesOfEverySide() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let stolen = await phone.id, macID = await mac.id, keys = try #require(await phone.engine.keys), ring = try #require(await phone.engine.keyring)
        try await mac.engine.remove(stolen)
        let helper = UUID().uuidString.lowercased(), helperKeys = try PrivateKeys.generate(enclave: false), macEntry = try #require(ring.devices.first { $0.id == macID })
        let forged = try ring.child(signer: stolen, keys: keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, details in
            SyncEngine.remove(macID, 0, &payload)
            payload.devices.append(.init(id: helper, keys: helperKeys.publicKeys, addedAt: macEntry.addedAt))
            details[helper] = .init(name: "Mac", kind: "mac")
        }
        let second = try forged.child(signer: helper, keys: helperKeys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in
            SyncEngine.remove(stolen, 0, &payload)
        }
        for version in [forged, second] { try await VaultStore(base: vault.store, vault: ring.vault).create(version.name, version.object) }
        let fresh = try vault.device("New"), sides = try await fresh.engine.keyringSides(with: vault.code)
        #expect(sides.count == 2 && sides.allSatisfy { $0.onEverySide.isEmpty })
        let theirs = try #require(sides.first { $0.devices.contains { $0.id == helper } })
        await #expect(throws: SyncError.notOnEverySide(helper)) {
            try await fresh.engine.recover(with: vault.code, keeping: [helper], keepingEdits: false, side: theirs.id, acceptingLosses: true)
        }
        try await fresh.engine.recover(with: vault.code, keepingEdits: false, side: theirs.id, acceptingLosses: true)
        #expect(await names(fresh) == ["New"])
    }

    /// Whoever can write to the store wraps versions again, which their IDs
    /// don't notice. A signature by the code's key is no proof of a new code.
    @Test func wrappingAVersionAgainChangesNothing() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], macID = await mac.id
        let late = try await added(vault) { try await mac.engine.recover(with: vault.code, keeping: [await phone.id], keepingEdits: true) }
        vault.store.hide { late.contains($0) }
        try await phone.engine.recover(with: vault.code, keeping: [macID], keepingEdits: true, acceptingLosses: true)
        vault.store.hide()
        let before = try await vault.device("Before").engine.keyringSides(with: vault.code).map(\.id)
        #expect(before.count == 1)
        for (name, object) in vault.store.all where name.hasPrefix("keys/") {
            let checked = try Keyring.decode(object)
            guard checked.payload.signer == Keyring.recoveryID else { continue }
            vault.store.all[name] = try Wire.encode(Keyring.Signed(payload: checked.signed.payload, signatures: checked.signed.signatures, recoveryProof: checked.signed.signatures))
        }
        let fresh = try vault.device("New")
        #expect(try await fresh.engine.keyringSides(with: vault.code).map(\.id) == before)
        try await fresh.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: true)
    }

    /// Two devices in the list have keys that nothing can be sealed to.
    @Test func aKeyNobodyCanSealToStopsNoRemoval() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let keys = try #require(await phone.engine.keys), id = await phone.id
        for _ in 0..<2 {
            let ring = try #require(await phone.engine.keyring), good = try PrivateKeys.generate(enclave: false).publicKeys, bad = UUID().uuidString.lowercased()
            let version = try ring.child(signer: id, keys: keys, now: vault.clock.now) { payload, _ in
                payload.devices.append(.init(id: bad, keys: PublicKeys(agreement: Data([1, 2, 3]), mldsa: good.mldsa, p256: good.p256), addedAt: vault.clock.now))
            }
            try await VaultStore(base: vault.store, vault: ring.vault).create(version.name, version.object)
            try await phone.sync()
        }
        try await mac.sync()
        #expect(await mac.engine.devices().count == 5)
        for device in await mac.engine.devices() where !device.isThisDevice && device.name != "iPad" { try await mac.engine.remove(device.id) }
        try await mac.set("person:ada", "note", "Still in step")
        try await vault.settle([mac, pad])
        try await expectSame([mac, pad])
        #expect(await names(pad) == ["Mac", "iPad"])
    }
}

/// What the store loses or damages.
@Suite struct RepairTests {
    /// One keyring version goes missing. Every device still has it.
    @Test(arguments: [1, 2, 3]) func aLostVersionComesBack(number: Int) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad")
        let name = try #require(vault.store.names("keys").first { $0.split(separator: "/")[2] == "\(number)" }), object = vault.store.all[name]
        vault.clock.advance(days: 3)
        vault.store.all[name] = nil
        func syncAll() async throws {
            for device in devices {
                let report = try await device.sync()
                #expect(!report.isWaiting && !report.isWaitingForKeyring && report.rejected.isEmpty && report.unavailable.isEmpty)
            }
        }
        // The store may only be late.
        try await syncAll()
        #expect(vault.store.all[name] == nil)
        vault.clock.advance(days: 0.1)
        try await syncAll()
        #expect(vault.store.all[name] == object)
        // Junk in its place goes too, within a week.
        vault.store.all[name] = Data("junk".utf8)
        vault.clock.advance(days: 8)
        try await syncAll()
        #expect(vault.store.all[name] == object)
        let fresh = try vault.device("New")
        try await fresh.engine.recover(with: vault.code, keepingEdits: false)
        try await expectSame([fresh, devices[0]])
    }

    /// Before anyone put it back, whoever has only the code doesn't lock out
    /// the devices that the missing version added.
    @Test func recoveringWaitsForAMissingVersion() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0]
        let name = try #require(vault.store.names("keys").first { $0.split(separator: "/")[2] == "2" })
        vault.store.all[name] = nil
        let fresh = try vault.device("New")
        for accepting in [false, true] {
            await #expect(throws: SyncError.keyringIncomplete) {
                try await fresh.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: accepting)
            }
        }
        // A device that knows the version isn't stopped, nor is one it adds,
        // for which it puts the version back at once.
        let added = try vault.device("Added")
        try await vault.pair(added, via: mac)
        try await expectSame([added, mac])
        try await mac.engine.recover(with: vault.code, keeping: [await devices[1].id, await devices[2].id, await added.id], keepingEdits: true, acceptingLosses: true)
        try await expectSame([added, mac])
        try await fresh.engine.recover(with: vault.code, keepingEdits: false, acceptingLosses: true)
        try await expectSame([fresh, mac])
    }

    /// Junk under the names of markers, by whoever can write to the store,
    /// keeps no stolen device in the vault.
    @Test(arguments: ["iPad", "Mac"]) func junkDoesntStopARemoval(under: String) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], root = try #require(await mac.engine.state.vault)
        let target = await devices.first { $0.name == under }!.id
        vault.store.all["seen/\(root)/\(target)/999"] = Sealer.magic + content(5000, seed: 3)
        try await mac.engine.remove(await devices[1].id)
        #expect(await names(mac) == ["Mac", "iPad"])
        try await mac.engine.recover(with: vault.code, keeping: [await devices[2].id], keepingEdits: true, acceptingLosses: true)
        #expect(try await mac.sync().isWaitingForKeyring == false)
    }

    /// iCloud Drive has a file on this device before it's in iCloud. Nothing
    /// that is safe there goes for something that isn't.
    @Test func nothingGoesForWhatIsOnlyHere() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0]
        for number in 0..<3 {
            try await mac.set("person:ada", "note", "\(number)")
            try await mac.sync()
        }
        try await vault.settle(devices)
        vault.store.keepHere { $0.hasPrefix("snap/") }
        try await mac.engine.writeSnapshot()
        let logs = Set(vault.store.names("log"))
        #expect(!logs.isEmpty)
        for _ in 0..<5 {
            try await mac.sync()
            vault.clock.advance(days: 10)
        }
        #expect(logs.isSubset(of: vault.store.names("log")))
        vault.store.keepHere()
        for _ in 0..<5 {
            try await mac.sync()
            vault.clock.advance(days: 10)
        }
        #expect(logs.isDisjoint(with: vault.store.names("log")))
    }
}

/// Which device wrote what, and what an entity's ID says.
@Suite struct WriterTests {
    private func writers(_ device: TestDevice, _ id: String) async throws -> Set<String> {
        let actors = try await device.engine.read(entityID(id)) { document in document.getHistory().compactMap { document.change(hash: $0)?.actorId } } ?? []
        return Set(actors.compactMap(SyncEngine.writer))
    }

    /// Also from before the vault, for devices that are gone, and in a
    /// snapshot.
    @Test func everyChangeNamesItsDevice() async throws {
        let vault = TestVault(), mac = try await vault.first(), phone = try vault.device("iPhone"), pad = try vault.device("iPad")
        try await pad.set("person:zoe", "name", "Zoe")
        try await vault.pair(phone, via: mac)
        try await vault.pair(pad, via: mac, keepingEdits: true)
        try await phone.set("person:ada", "phone", "1")
        try await phone.write("note:hello", text: "Hello from the iPhone")
        try await vault.settle([mac, phone, pad])
        let ids = (await mac.id, await phone.id, await pad.id)
        #expect(try await writers(mac, "person:ada") == [ids.0, ids.1])
        // The genesis change is everyone's.
        #expect(try await writers(mac, "note:hello") == [ids.0, ids.1])
        #expect(try await writers(mac, "person:zoe") == [ids.2])
        try await mac.engine.remove(ids.1)
        try await mac.engine.writeSnapshot()
        try await vault.settle([mac, pad])
        let new = try vault.device("New")
        try await vault.pair(new, via: mac)
        #expect(try await writers(new, "person:ada") == [ids.0, ids.1])
        for (id, name) in [(ids.0, "Mac"), (ids.1, "iPhone"), (ids.2, "iPad")] {
            let writer = await new.engine.writer(id)
            #expect(writer?.name == name && writer?.isThisDevice == false)
        }
        #expect(await mac.engine.writer(ids.0)?.isThisDevice == true)
        #expect(await mac.engine.writer(UUID().uuidString.lowercased()) == nil)
    }

    /// Two entities of different kinds that share a UUID are two entities.
    @Test func erasingOneKindLeavesTheOther() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let uuid = UUID().uuidString.lowercased(), draft = "draft:\(uuid)", note = "text:\(uuid)"
        try await mac.set(draft, "x", "draft")
        try await mac.set(note, "x", "keep me")
        try await vault.settle(devices)
        try await mac.engine.delete(entityID(draft))
        for _ in 0..<5 {
            try await vault.settle(devices, rounds: 1)
            vault.clock.advance(days: 1.5)
        }
        #expect(try await mac.engine.main.isErased(entityID(draft)))
        try await mac.set(note, "x", "edited")
        try await vault.settle(devices)
        #expect(try await phone.value(note, "x") == "edited")
        let new = try vault.device("New")
        try await vault.pair(new, via: phone)
        try await expectSame([mac, phone, new])
        #expect(try await new.value(note, "x") == "edited")
    }

    /// What was erased in one vault may live in another.
    @Test(arguments: [false, true]) func erasedNamesStayInTheirVault(keeping: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let person = try #require(EntityID.random(kind: "person"))
        try await mac.set(person.description, "name", "Ada")
        try await vault.settle(devices)
        try await mac.engine.remove(await phone.id)
        await #expect(throws: SyncError.removed) { try await phone.sync() }
        try await phone.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        try await phone.engine.delete(person)
        for _ in 0..<3 {
            try await phone.sync()
            vault.clock.advance(days: 1.5)
        }
        #expect(try await phone.engine.main.isErased(person))
        try await mac.set(person.description, "name", "Ada, edited since")
        try await mac.sync()
        try await vault.pair(phone, via: mac, keepingEdits: keeping)
        try await vault.settle(devices)
        #expect(try await phone.value(person.description, "name") == "Ada, edited since")
        try await expectSame(devices)
    }

    @Test func everyDeviceKnowsHowOldTheCodeIs() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone")
        vault.clock.advance(days: 5)
        try await devices[0].engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        let changed = vault.clock.now
        try await vault.settle(devices)
        for device in devices { #expect(abs(try #require(await device.engine.recoveryCodeSavedAt).timeIntervalSince(changed)) < 1) }
    }
}
