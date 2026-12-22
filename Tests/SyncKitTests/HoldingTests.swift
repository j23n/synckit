import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

/// What a device keeps to itself while the vault lists a device that someone
/// removed.
@Suite struct HoldingTests {
    /// The names that `body` adds to the store.
    private func added(_ vault: TestVault, _ body: () async throws -> Void) async throws -> Set<String> {
        let before = Set(vault.store.all.keys)
        try await body()
        return Set(vault.store.all.keys).subtracting(before)
    }

    /// The Mac removes the stolen iPhone, and the iPad follows. At the same
    /// moment the person removed the Mac on the Studio, which voids that. The
    /// iPad writes in between, and holds edits once it has seen both.
    private struct Household {
        let vault = TestVault()
        var studio: TestDevice, phone: TestDevice, pad: TestDevice, mac: TestDevice
        var stolen: String
        let padStore: HookStore

        init() async throws {
            let devices = try await vault.devices("Studio", "iPhone", "Mac")
            (studio, phone, mac) = (devices[0], devices[1], devices[2])
            padStore = HookStore(vault.store)
            pad = try TestDevice("iPad", padStore, vault.clock)
            try await vault.pair(pad, via: studio)
            try await vault.settle(devices + [pad])
            stolen = await phone.id
        }

        func cross() async throws {
            let before = Set(vault.store.all.keys)
            try await studio.engine.remove(await mac.id)
            let late = Set(vault.store.all.keys).subtracting(before)
            vault.store.hide { late.contains($0) }
            try await mac.engine.remove(stolen)
            try await vault.settle([pad, mac])
        }

        /// Everyone sees everything.
        func hold() async throws {
            vault.store.hide()
            #expect(try await pad.sync().heldFor == [stolen])
        }

        func expectSecret(_ comment: Comment? = nil) async throws {
            _ = try? await phone.sync()
            #expect(try await phone.value("person:ada", "secret") == nil, comment)
        }
    }

    enum Step: CaseIterable { case wait, syncElsewhere, addDevice, changeCode, startOver }

    /// Whatever the devices do before the person decides, the iPhone can't
    /// read what was written after its removal.
    @Test(arguments: Step.allCases) func nothingReachesTheRemovedDevice(_ step: Step) async throws {
        let home = try await Household(), vault = home.vault
        try await home.cross()
        let backup = try await home.pad.backup()
        try await home.pad.set("person:ada", "secret", "After the removal")
        try await home.pad.sync()
        if step == .startOver { try await home.pad.restore(backup) }
        if step == .syncElsewhere { vault.store.hide() } else if step == .startOver {
            vault.store.hide()
            for _ in 0..<2 { _ = try? await home.pad.sync() }
            #expect(await home.pad.engine.state.heldFor == [home.stolen])
        } else { try await home.hold() }
        switch step {
        case .wait:
            vault.clock.advance(days: 1.5)
            #expect(try await home.pad.sync().heldFor == [home.stolen])
        case .syncElsewhere:
            vault.clock.advance(days: 1.5)
            try await home.studio.sync()
        case .addDevice: try? await vault.pair(try vault.device("New"), via: home.pad)
        case .changeCode: try await home.pad.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        case .startOver: break
        }
        try await home.expectSecret()
    }

    /// An edit made without knowing of a deletion wins, also when it had to
    /// wait. So the deletion can't be settled meanwhile.
    @Test func erasingWaitsForHeldEdits() async throws {
        let home = try await Household(), vault = home.vault, photo = try #require(EntityID.random(kind: "photo"))
        try await home.studio.set(photo.description, "place", "Rome")
        try await vault.settle([home.studio, home.phone, home.pad, home.mac])
        try await home.cross()
        try await home.hold()
        try await home.pad.set(photo.description, "place", "Paris")
        try await home.studio.engine.trust(home.stolen)
        try await vault.settle([home.pad, home.studio, home.phone])
        #expect(try await home.studio.value(photo.description, "place") == "Rome")
        try await home.studio.engine.delete(photo)
        for _ in 0..<4 {
            try await vault.settle([home.studio, home.phone, home.pad], rounds: 2)
            vault.clock.advance(days: 1.5)
        }
        #expect(try await home.pad.value(photo.description, "place") == "Paris")
        try await home.pad.engine.trust(home.stolen)
        try await vault.settle([home.studio, home.phone, home.pad])
        #expect(try await home.studio.value(photo.description, "place") == "Paris")
        #expect(try await home.pad.value(photo.description, "place") == "Paris")
    }

    /// The same for a photo's file that a held edit refers to.
    @Test func collectingWaitsForHeldEdits() async throws {
        let home = try await Household(), vault = home.vault, album = entityID("album:a")
        let reference = try await home.studio.engine.attach(home.studio.file(1000), to: album, as: "cover")
        try await home.studio.sync()
        try await home.studio.engine.uploadBlobs()
        try await vault.settle([home.studio, home.phone, home.pad, home.mac])
        try await home.cross()
        try await home.hold()
        try await home.pad.set("album:b", "blob.cover", reference.description)
        try await home.studio.engine.trust(home.stolen)
        try await home.studio.engine.edit(album) { try $0.delete(obj: .ROOT, key: "blob.cover") }
        for _ in 0..<3 {
            try await vault.settle([home.studio, home.phone, home.pad], rounds: 2)
            vault.clock.advance(days: 1.5)
        }
        try await home.pad.engine.trust(home.stolen)
        try await vault.settle([home.studio, home.phone, home.pad])
        #expect(try await home.studio.value("album:b", "blob.cover") == reference.description)
        #expect(try await home.phone.blob(reference) == content(1000, seed: 1))
    }

    /// It might be the only copy that a device the person trusts can get.
    @Test func aDeviceThatHoldsEditsKeepsItsFiles() async throws {
        let home = try await Household()
        try await home.cross()
        let reference = try await home.studio.engine.attach(home.studio.file(1000), to: entityID("album:a"), as: "cover")
        home.vault.store.hide()
        try await home.studio.sync()
        try await home.studio.engine.trust(home.stolen)
        try await home.studio.sync()
        try await home.studio.engine.uploadBlobs()
        try await home.hold()
        try await home.pad.engine.download(reference)
        #expect(try await home.pad.engine.evict(reference) == false)
    }

    /// The person let the iPhone stay once. Later it's stolen.
    @Test func anAnswerCountsUntilTheNextRemoval() async throws {
        let home = try await Household(), vault = home.vault
        try await home.cross()
        try await home.hold()
        try await home.pad.engine.trust(home.stolen)
        try await home.studio.sync()
        try await home.studio.engine.trust(home.stolen)
        let new = try vault.device("New")
        try await vault.pair(new, via: home.studio)
        try await vault.settle([home.studio, home.phone, home.pad, new])
        let late = try await added(vault) { try await home.studio.engine.remove(await new.id) }
        vault.store.hide { late.contains($0) }
        if try await new.sync().heldFor.contains(home.stolen) { try await new.engine.trust(home.stolen) }
        try await new.engine.remove(home.stolen)
        try await vault.settle([home.pad, new])
        #expect(await home.pad.engine.devices().contains { $0.id == home.stolen } == false)
        try await home.pad.set("person:ada", "secret", "After the removal")
        try await home.hold()
        try await home.expectSecret()
    }

    /// Two devices removed each other. Changing the code chooses nobody.
    @Test func changingTheCodeAnswersNothing() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), pad = devices[2], stolen = await devices[1].id
        let late = try await added(vault) { try await devices[0].engine.remove(stolen) }
        vault.store.hide { late.contains($0) }
        try await devices[1].engine.remove(await devices[0].id)
        try await pad.sync()
        vault.store.hide()
        try await pad.set("person:ada", "secret", "After it saw the removal")
        #expect(try await pad.sync().heldFor == [stolen])
        try await pad.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        #expect(try await pad.sync().heldFor == [stolen])
        _ = try? await devices[1].sync()
        #expect(try await devices[1].value("person:ada", "secret") == nil)
    }

    /// The Mac removes the stolen iPhone, and maybe the iPhone the Mac, while
    /// the person changes the code on the iPad.
    @Test(arguments: [false, true]) func aRemovalSurvivesAChangeOfTheCode(isAnswered: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let stolen = await phone.id
        let removal = try await added(vault) { try await mac.engine.remove(stolen) }
        vault.store.hide { removal.contains($0) }
        let answer = isAnswered ? try await added(vault) { try await phone.engine.remove(await mac.id) } : []
        vault.store.hide { removal.contains($0) || answer.contains($0) }
        try await pad.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        vault.store.hide()
        for _ in 0..<4 {
            try await vault.settle([pad, mac], rounds: 1)
            vault.clock.advance(days: 1.5)
        }
        try await pad.set("person:ada", "secret", "After")
        try await pad.sync()
        _ = try? await phone.sync()
        #expect(try await phone.value("person:ada", "secret") == nil)
        #expect(await pad.engine.devices().contains { $0.id == stolen } == false)
    }

    /// A recovery that removes the stolen iPhone crosses a change of the code.
    @Test func aRecoveryThatLostStillSpeaks() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let new = try vault.device("New"), macID = await mac.id, padID = await pad.id, stolen = await phone.id
        let late = try await added(vault) { try await new.engine.recover(with: vault.code, keeping: [macID, padID], keepingEdits: true) }
        vault.store.hide { late.contains($0) }
        try await mac.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        vault.store.hide()
        try await vault.settle([mac, pad])
        try await pad.set("person:ada", "secret", "After")
        let report = try await pad.sync()
        let isListed = await pad.engine.devices().contains { $0.id == stolen }
        #expect(!isListed || report.heldFor == [stolen])
        _ = try? await phone.sync()
        #expect(try await phone.value("person:ada", "secret") == nil)
    }

    /// Everyone saw the iPhone's removal. Then it writes a version that
    /// removes the others.
    @Test func aRemovedDeviceMakesNobodyHold() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let id = await phone.id, keys = try #require(await phone.engine.keys), ring = try #require(await phone.engine.keyring)
        try await mac.engine.remove(id)
        try await vault.settle([mac, pad])
        let forged = try ring.child(signer: id, keys: keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in
            for device in payload.devices where device.id != id { SyncEngine.remove(device.id, 0, &payload) }
        }
        try await VaultStore(base: vault.store, vault: ring.vault).create(forged.name, forged.object)
        try await mac.set("person:ada", "note", "x")
        #expect(try await mac.sync().heldFor.isEmpty)
        #expect(try await pad.sync().heldFor.isEmpty)
        #expect(try await pad.value("person:ada", "note") == "x")
    }

    /// Two devices remove each other, and a third adds one. Everyone else
    /// goes on with the third's version, and the person decides.
    @Test func aFightStopsNobodyElse() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Studio")
        let mac = devices[0], phone = devices[1], pad = devices[2], studio = devices[3], macID = await mac.id, stolen = await phone.id
        let first = try await added(vault) { try await mac.engine.remove(stolen) }
        vault.store.hide { first.contains($0) }
        let second = try await added(vault) { try await phone.engine.remove(macID) }
        vault.store.hide { first.contains($0) || second.contains($0) }
        let new = try vault.device("New")
        try await vault.pair(new, via: pad)
        vault.store.hide()
        let version = await pad.engine.keyring?.id
        #expect(try await studio.sync().heldFor == [macID, stolen])
        #expect(await studio.engine.keyring?.id == version)
        try await studio.engine.trust(macID)
        try await studio.engine.remove(stolen)
        try await vault.settle([studio, pad, new, mac])
        for device in [pad, new] where try await device.sync().heldFor == [macID] { try await device.engine.trust(macID) }
        try await studio.set("person:ada", "note", "After the fight")
        try await vault.settle([studio, pad, new, mac])
        try await expectSame([studio, pad, new, mac])
        #expect(Set(await studio.engine.devices().map(\.name)) == ["Studio", "iPad", "New", "Mac"])
    }

    /// The decision to hold is saved with the version. So a photo doesn't go
    /// up when the sync that finds the iPhone listed again breaks off.
    @Test func noFileSlipsOutBeforeHolding() async throws {
        let home = try await Household(), vault = home.vault
        try await home.cross()
        _ = try await home.pad.engine.attach(home.pad.file(1000), to: entityID("album:a"), as: "cover")
        vault.clock.advance(days: 1.5)
        vault.store.hide()
        home.padStore.on(create: { name in if name.hasPrefix("keys/") { throw ObjectStoreError.unavailable(name) } })
        _ = try? await home.pad.sync()
        home.padStore.on()
        _ = try? await home.pad.engine.uploadBlobs()
        #expect(vault.store.names("blob").isEmpty)
    }

    /// A removal that lost is made again. A photo that goes up meanwhile
    /// isn't for the iPhone.
    @Test func noFileSlipsOutWhileARemovalIsMadeAgain() async throws {
        for _ in 0..<20 {
            let home = try await Household(), vault = home.vault, new = try vault.device("New")
            let late = try await added(vault) { try await vault.pair(new, via: home.studio) }
            vault.store.hide { late.contains($0) }
            try await home.mac.engine.remove(home.stolen)
            try await vault.settle([home.pad, home.mac])
            let first = try #require(await home.studio.engine.keyring), second = try #require(await home.mac.engine.keyring)
            guard first.id.hex < second.id.hex else { continue }
            _ = try await home.pad.engine.attach(home.pad.file(1000), to: entityID("album:a"), as: "cover")
            vault.store.hide()
            let once = Once(), pad = home.pad
            home.padStore.on(create: { name in if name.hasPrefix("keys/"), once.take() { _ = try? await pad.engine.uploadBlobs() } })
            try await pad.sync()
            home.padStore.on()
            try await pad.engine.uploadBlobs()
            #expect(!vault.store.names("blob").isEmpty)
            _ = try? await home.phone.sync()
            let ring = try #require(await home.phone.engine.keyring)
            for (name, object) in vault.store.all where name.hasPrefix("blob/") {
                #expect((try? ring.sealer.open(object, name: name.replacingOccurrences(of: "/" + ring.vault, with: ""))) == nil)
            }
            return
        }
        Issue.record("the removal always won")
    }
}
