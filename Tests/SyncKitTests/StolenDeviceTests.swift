import Crypto
import Foundation
import Testing
@testable import SyncKit

/// What someone can do who took a device of the vault and writes their own
/// software for it.
@Suite struct StolenDeviceTests {
    private func added(_ vault: TestVault, _ body: () async throws -> Void) async throws -> Set<String> {
        let before = Set(vault.store.all.keys)
        try await body()
        return Set(vault.store.all.keys).subtracting(before)
    }

    /// Tries to open logs with the keys of a version.
    private func expectSecret(_ logs: Set<String>, _ vault: TestVault, from ring: Keyring, _ comment: Comment? = nil) {
        #expect(!logs.isEmpty)
        for name in logs {
            let inner = "log/" + name.split(separator: "/").dropFirst(2).joined(separator: "/")
            #expect(throws: (any Error).self, comment) { try ring.sealer.open(vault.store.all[name]!.dropLast(Signatures.mldsaSize + Signatures.p256Size), name: inner) }
        }
    }

    // MARK: New IDs

    /// Out by its own hand, with a vault key it chose, it would read on
    /// without being in anyone's list.
    @Test func itCantLeaveUnseen() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), thief = try await Thief(devices[1], vault)
        let newKeys = try PrivateKeys.generate(enclave: false), new = newKeys.id
        let valid = try thief.takingNewID(newKeys)
        #expect(Keyring.isValidChild(valid.checked, of: thief.ring.checked))
        // Without a new ID, with two, and with one while another goes.
        var alone = valid.payload, two = valid.payload, more = valid.payload
        alone.devices.removeAll { $0.id == new }
        alone.vaultKeys.removeAll { $0.recipient == new }
        let second = PublicKeys.madeUp()
        two.devices.append(.init(id: second.deviceID, keys: second, addedAt: Date()))
        two.vaultKeys.append(.init(recipient: second.deviceID, key: two.vaultKeys[0].key))
        let mac = await devices[0].id
        SyncEngine.remove(mac, 1, &more)
        more.vaultKeys.removeAll { $0.recipient == mac }
        for payload in [alone, two, more] { #expect(try !Keyring.isValidChild(thief.sign(payload), of: thief.ring.checked)) }
    }

    /// It takes a new ID, and the person removes that. Everyone follows, and
    /// then it signs a version with its first keys that takes the vault.
    @Test func itsFirstIDIsOutToo() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2]
        let thief = try await Thief(devices[1], vault), secondKeys = try PrivateKeys.generate(enclave: false), thirdKeys = try PrivateKeys.generate(enclave: false)
        let own = try thief.takingNewID(secondKeys), second = secondKeys.id, third = thirdKeys.id
        try await thief.store.create(own.name, own.object)
        try await vault.settle([mac, pad])
        try await mac.engine.remove(second)
        for _ in 0..<3 { try await vault.settle([mac, pad]); vault.clock.advance(days: 1.5) }

        let macID = await mac.id
        let forged = try thief.sibling(of: own.id, after: thief.ring) { payload in
            SyncEngine.remove(macID, 0, &payload)
            payload.devices.append(.init(id: third, keys: thirdKeys.publicKeys, addedAt: vault.clock.now))
        }
        try await thief.store.create(forged.name, forged.object)
        try await mac.sync()
        try await pad.set("person:ada", "secret", "After the removal")
        let logs = try await added(vault) {
            // It can still make the iPad ask about the Mac.
            #expect(try await pad.sync().heldFor == [macID])
            try await pad.engine.trust(macID)
            try await pad.sync()
        }.filter { $0.hasPrefix("log/") }
        for device in [mac, pad] { #expect(Set(await device.engine.devices().map(\.name)) == ["Mac", "iPad"]) }
        expectSecret(logs, vault, from: forged)
        // Only once.
        let again = try thief.sibling(of: own.id, after: thief.ring) { SyncEngine.remove(macID, 1, &$0) }
        try await thief.store.create(again.name, again.object)
        #expect(try await pad.sync().heldFor.isEmpty)
        try await vault.settle([mac, pad])
        try await expectSame([mac, pad])
    }

    /// It takes a new ID, and next to that removes everyone else.
    @Test func itsFirstIDStopsNoChange() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2]
        let thief = try await Thief(devices[1], vault), secondKeys = try PrivateKeys.generate(enclave: false)
        let own = try thief.takingNewID(secondKeys), second = secondKeys.id
        var other = own
        while other.id.hex <= own.id.hex {
            other = try thief.ring.child(signer: thief.id, keys: thief.keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in thief.removeOthers(&payload) }
        }
        for version in [own, other] { try await thief.store.create(version.name, version.object) }
        for _ in 0..<2 { try await vault.settle([mac, pad]); vault.clock.advance(days: 1.5) }
        for device in [mac, pad] {
            try await device.engine.remove(second)
            for id in try await device.sync().heldFor { try await device.engine.trust(id) }
        }
        try await vault.settle([mac, pad])
        let versions = vault.store.names("keys").count
        try await vault.settle([mac, pad])
        #expect(vault.store.names("keys").count == versions, "new versions with every sync")
        for device in [mac, pad] { #expect(Set(await device.engine.devices().map(\.name)) == ["Mac", "iPad"]) }
        try await mac.set("person:ada", "note", "x")
        try await vault.settle([mac, pad])
        try await expectSame([mac, pad])
    }

    // MARK: What it writes

    /// Listed again after its removal was voided, it claims to have the key
    /// that it mustn't get.
    @Test(arguments: [false, true]) func aFalseClaimGetsNoKey(claims: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Studio", "iPhone", "iPad", "Mac")
        let studio = devices[0], phone = devices[1], pad = devices[2], mac = devices[3], stolen = await phone.id
        let late = try await added(vault) { try await studio.engine.remove(await mac.id) }
        vault.store.hide { late.contains($0) }
        try await mac.engine.remove(stolen)
        try await vault.settle([pad, mac])
        let key = try #require(await pad.engine.keyring).payload.keyID
        let logs = try await added(vault) {
            try await pad.set("person:ada", "secret", "After the removal")
            try await pad.sync()
        }.filter { $0.hasPrefix("log/") }
        vault.store.hide()
        try await phone.sync()
        let thief = try await Thief(phone, vault)
        if claims {
            var payload = thief.next
            payload.earlier.append(.init(keyID: key, key: Data(count: 100)))
            let forged = try thief.sign(payload)
            #expect(Keyring.isValidChild(forged, of: thief.ring.checked))
            try await thief.store.create(forged.name, forged.object)
        }
        #expect(try await pad.sync().heldFor == [stolen])
        // The person adds a device there before deciding.
        try? await vault.pair(try vault.device("New"), via: pad)
        let ring = try #require(await pad.engine.keyring)
        #expect(ring.isCurrent(stolen))
        expectSecret(logs, vault, from: try Keyring.open(ring.checked, reader: stolen, keys: thief.keys))
    }

    enum Stuffing: CaseIterable { case name, keys, bigKeys, devices, publicKeys }

    /// It fills a version so that hardly anything fits into one after it.
    @Test(arguments: Stuffing.allCases) func aFullVersionStopsNobody(_ stuffing: Stuffing) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2]
        let thief = try await Thief(devices[1], vault), sealer = thief.ring.sealer
        var payload = thief.next
        func seal(_ key: SymmetricKey) throws -> Keyring.EarlierKey {
            let id = Sealer.keyID(key, vault: thief.ring.vault)
            return .init(keyID: id, key: try sealer.seal(key.withUnsafeBytes { Data($0) }, name: "earlier/\(id.hex)", padded: false))
        }
        switch stuffing {
        case .name:
            var details = thief.ring.details
            details[thief.id]?.name = String(repeating: "x", count: 15_800_000)
            let plain = try Wire.encode(details)
            payload.details = try sealer.seal(UInt32(plain.count).bytes + plain, name: "details/\(payload.version)", padded: false)
        case .keys: for _ in 0..<20_000 { payload.earlier.append(try seal(SymmetricKey(size: .bits256))) }
        case .bigKeys: payload.earlier.append(try seal(SymmetricKey(size: .init(bitCount: 15_000_000 * 8))))
        case .devices, .publicKeys:
            var keys = thief.keys.publicKeys
            if stuffing == .publicKeys { keys.agreement = Data(count: 15_000_000) }
            for _ in 0..<(stuffing == .devices ? 998 : 1) {
                let id = UUID().uuidString.lowercased()
                payload.devices.append(.init(id: id, keys: keys, addedAt: vault.clock.now))
                payload.vaultKeys.append(.init(recipient: id, key: .init(encapsulated: Data(), ciphertext: Data())))
            }
        }
        let forged = try thief.sign(payload), isValid = Keyring.isValidChild(forged, of: thief.ring.checked)
        #expect(isValid == [.name, .keys, .bigKeys].contains(stuffing))
        guard isValid else {
            guard stuffing == .devices else { return }
            // One less is valid, and can be removed again.
            let last = payload.devices.removeLast().id
            payload.vaultKeys.removeAll { $0.recipient == last }
            let full = try thief.sign(payload)
            #expect(Keyring.isValidChild(full, of: thief.ring.checked))
            try await thief.store.create(full.name, full.object)
            try await mac.engine.remove(thief.id)
            #expect(try #require(await mac.engine.keyring).object.count < Keyring.mostBytes / 2)
            return
        }
        try await thief.store.create(forged.name, forged.object)
        try await vault.settle([mac, pad], rounds: 1)
        #expect(await pad.engine.keyring?.id == forged.id)
        try await mac.engine.remove(thief.id)
        try await mac.set("person:ada", "note", "x")
        try await vault.settle([mac, pad])
        #expect(await pad.engine.devices().count == 2)
        #expect(try await pad.value("person:ada", "note") == "x")
        #expect(try #require(await mac.engine.keyring).object.count < 1_000_000)
    }

    /// Another device's name on its entry could make the person remove the
    /// wrong one.
    @Test func itCantTakeAnothersName() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), pad = devices[2], macID = await devices[0].id
        let thief = try await Thief(devices[1], vault)
        let next = try thief.ring.child(signer: thief.id, keys: thief.keys, now: vault.clock.now) { _, details in
            (details[thief.id], details[macID]) = (details[macID], details[thief.id])
        }
        try await thief.store.create(next.name, next.object)
        try await pad.sync()
        #expect(await pad.engine.keyring?.id == next.id)
        let listed = await pad.engine.devices()
        #expect(listed.first { $0.id == thief.id }?.name == "iPhone")
        #expect(listed.first { $0.id == macID }?.name == "Mac")
        #expect(await pad.engine.writer(macID)?.name == "Mac")
    }

    /// It adds another device, and both name a version nobody has.
    @Test func twoThatHoldEveryoneUpCanBeRemoved() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0]
        let thief = try await Thief(devices[1], vault), helperKeys = try PrivateKeys.generate(enclave: false), helper = helperKeys.id
        let next = try thief.ring.child(signer: thief.id, keys: thief.keys, now: vault.clock.now) { payload, _ in
            payload.devices.append(.init(id: helper, keys: helperKeys.publicKeys, addedAt: vault.clock.now))
        }
        try await thief.store.create(next.name, next.object)
        let marker = SeenBody(applied: [:], keyring: thief.ring.id, at: Date(), formats: [1]), unknown = Data(repeating: 9, count: 32)
        try await thief.write("seen/\(thief.id)/999", marker, namingKeyring: unknown)
        try await thief.write("seen/\(helper)/999", marker, namingKeyring: unknown, keys: helperKeys)
        #expect(try await mac.sync().waitingFor == [thief.id, helper])
        for id in [thief.id, helper] { try await mac.engine.remove(id) }
        #expect(try await mac.sync().waitingFor.isEmpty)
        #expect(Set(await mac.engine.devices().map(\.name)) == ["Mac", "iPad"])
    }

    // MARK: Removing it

    /// The iPad holds its edits, and a log of the iPhone names logs of the iPad
    /// that it never wrote.
    @Test func aLieDoesntStopItsRemoval() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Studio")
        let mac = devices[0], phone = devices[1], pad = devices[2], studio = devices[3], stolen = await phone.id
        let thief = try await Thief(phone, vault)
        let first = try await added(vault) { try await mac.engine.remove(stolen) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        vault.store.hide()
        let number = (await phone.engine.state.applied[stolen] ?? 0) + 1
        try await thief.write("log/\(stolen)/\(number)/\(UUID().uuidString.lowercased())", LogBody(after: [await pad.id: 1000, await studio.id: 1000], operations: []))
        for _ in 0..<3 {
            for device in [pad, studio] { #expect(try await device.sync().heldFor.contains(stolen)) }
            vault.clock.advance(days: 3)
        }
        for device in [pad, studio] { try await device.engine.remove(stolen) }
        #expect(await !pad.engine.devices().contains { $0.id == stolen })
    }

    /// The person let the iPhone stay once. Later it's stolen, and another
    /// device's removal of it doesn't count.
    @Test func anOldAnswerDoesntHideANewRemoval() async throws {
        let vault = TestVault(), devices = try await vault.devices("Studio", "iPhone", "iPad", "Mac", "Mini")
        let studio = devices[0], phone = devices[1], pad = devices[2], mac = devices[3], mini = devices[4], id = await phone.id
        let late = try await added(vault) { try await studio.engine.remove(await mac.id) }
        vault.store.hide { late.contains($0) }
        try await mac.engine.remove(id)
        try await vault.settle([pad, mac])
        vault.store.hide()
        for device in [pad, studio, mini] where try await device.sync().heldFor == [id] { try await device.engine.trust(id) }
        try await vault.settle([studio, phone, pad, mini])
        try await expectSame([studio, phone, pad, mini])
        vault.clock.advance(days: 60)
        try await vault.settle([studio, phone, pad, mini])
        let removal = try await added(vault) { try await mini.engine.remove(id) }
        vault.store.hide { removal.contains($0) }
        try await studio.engine.remove(await mini.id)
        vault.store.hide()
        #expect(try await pad.sync().heldFor == [id])
        #expect(await pad.engine.devices().contains { $0.id == id })
        try await pad.set("person:ada", "secret", "After it saw the removal")
        try await pad.sync()
        _ = try? await phone.sync()
        #expect(try await phone.value("person:ada", "secret") == nil)
    }

    /// The iPhone's removal of the iPad reaches it before the Mac's of the
    /// iPhone does, which voids it.
    @Test func aVoidRemovalIsUndone() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2], padID = await pad.id
        let removal = try await added(vault) { try await mac.engine.remove(await phone.id) }
        vault.store.hide { removal.contains($0) }
        try await phone.engine.remove(padID)
        for _ in 0..<2 { await #expect(throws: SyncError.removed) { try await pad.sync() } }
        #expect(await pad.engine.phase == .removed)
        vault.store.hide()
        #expect(try await mac.sync().heldFor == [padID])
        try await mac.engine.trust(padID)
        try await mac.set("person:ada", "note", "x")
        try await mac.sync()
        try await pad.sync()
        #expect(await pad.engine.phase == .on)
        try await vault.settle([mac, pad])
        #expect(try await pad.value("person:ada", "note") == "x")
        try await expectSame([mac, pad])
    }

    // MARK: What it adds

    /// It adds a device with its own keys under the iPad's ID, next to the
    /// version that added the iPad.
    @Test func itCantTakeAnothersPlace() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], padID = await devices[2].id
        let thief = try await Thief(devices[1], vault), second = try await thief.version(2, of: mac), own = PublicKeys.madeUp()
        for (id, isValid) in [(padID, false), (own.deviceID, true), (own.deviceID.uppercased(), false)] {
            let added = try second.child(signer: thief.id, keys: thief.keys, now: vault.clock.now, mayBeInvalid: true) { payload, _ in
                payload.devices.append(.init(id: id, keys: own, addedAt: vault.clock.now))
            }
            #expect(Keyring.isValidChild(added.checked, of: second.checked) == isValid)
        }
    }
}
