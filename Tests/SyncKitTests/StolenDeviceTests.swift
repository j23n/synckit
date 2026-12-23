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
            for _ in 0..<(stuffing == .devices ? 998 : 1) {
                var keys = PublicKeys.madeUp()
                if stuffing == .publicKeys { keys.agreement = Data(count: 15_000_000) }
                let id = keys.deviceID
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

    /// The Mac adds the iPhone, which is stolen, and removes it. The person
    /// uses the code on the iPad, which hasn't seen either.
    @Test func aRecoveryBringsNoRemovedDeviceBack() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad"), mac = devices[0], pad = devices[1], phone = try vault.device("iPhone")
        let late = try await added(vault) {
            try await vault.pair(phone, via: mac)
            try await mac.sync()
            try await mac.engine.remove(await phone.id)
        }
        let stolen = await phone.id, thief = try await Thief(phone, vault)
        #expect(await mac.engine.devices().map(\.name).contains("iPhone") == false)
        vault.store.hide { late.contains($0) }
        try await pad.engine.recover(with: vault.code, keeping: [await mac.id], keepingEdits: true, acceptingLosses: true)
        vault.store.hide()
        let logs = try await added(vault) {
            for _ in 0..<3 {
                try await mac.set("person:ada", "secret", "After the removal")
                try await mac.sync()
                try await pad.sync()
                vault.clock.advance(days: 2)
            }
        }
        #expect(await mac.engine.devices().contains { $0.id == stolen } == false)
        #expect(!logs.isEmpty)
        #expect(try await readable(logs, vault, by: thief, on: mac).isEmpty)
    }

    /// The Mac adds the iPhone, and the iPad removes it. A version from before
    /// wins, of the Studio, which hadn't seen either.
    @Test func anAdditionMadeAgainGivesNothingAway() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "Studio"), mac = devices[0], pad = devices[1], studio = devices[2]
        let phone = try vault.device("iPhone"), parent = try #require(await mac.engine.keyring).id
        var late = try await added(vault) {
            try await vault.pair(phone, via: mac)
            try await mac.sync()
            try await pad.sync()
        }
        let stolen = await phone.id, thief = try await Thief(phone, vault)
        late.formUnion(try await added(vault) { try await pad.engine.remove(stolen) })
        try await vault.settle([mac, pad])
        #expect(await mac.engine.devices().contains { $0.id == stolen } == false)
        let first = try #require(try await versions(mac, thief.ring.vault).first { $0.payload.parent == parent })
        // The Studio's version, with a lower ID.
        let ring = try #require(await studio.engine.keyring), keys = try #require(await studio.engine.keys), studioID = await studio.id
        let other = PublicKeys.madeUp()
        #expect(ring.id == parent)
        var wins = ring
        for attempt in 1... {
            wins = try ring.child(signer: studioID, keys: keys, now: vault.clock.now.addingTimeInterval(Double(attempt))) { payload, _ in
                payload.devices.append(.init(id: other.deviceID, keys: other, addedAt: vault.clock.now))
            }
            if wins.id.hex < first.id.hex { break }
        }
        try await VaultStore(base: vault.store, vault: ring.vault).create(wins.name, wins.object)
        try await mac.set("person:ada", "secret", "After the removal")
        let logs = try await added(vault) {
            try await mac.sync()
        }
        #expect(!logs.isEmpty)
        #expect(try await readable(logs, vault, by: thief, on: mac).isEmpty)
    }

    /// The thief's version adds a device and has a key for the Mac and the
    /// iPad that doesn't open. It loses.
    @Test func aLosingVersionStopsNobody() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2]
        let thief = try await Thief(devices[1], vault), helper = PublicKeys.madeUp()
        try await vault.pair(try vault.device("New"), via: mac)
        let winner = try #require(await mac.engine.keyring)
        for attempt in 1... {
            var payload = thief.next
            payload.createdAt = Date(timeIntervalSince1970: Double(attempt))
            payload.devices.append(.init(id: helper.deviceID, keys: helper, addedAt: vault.clock.now))
            payload.vaultKeys = payload.devices.map { .init(recipient: $0.id, key: .init(encapsulated: Data(), ciphertext: Data())) } + [.init(recipient: "recovery", key: .init(encapsulated: Data(), ciphertext: Data()))]
            let forged = try thief.sign(payload)
            guard forged.id.hex > winner.id.hex else { continue }
            #expect(Keyring.isValidChild(forged, of: thief.ring.checked))
            try await thief.store.create(forged.name, forged.object)
            break
        }
        for device in [mac, pad] {
            do { try await device.sync() } catch { Issue.record("\(device.name) can't sync: \(error)") }
        }
        do { try await mac.engine.remove(thief.id) } catch { Issue.record("the Mac can't remove it: \(error)") }
        #expect(await mac.engine.devices().contains { $0.id == thief.id } == false)
        vault.clock.advance(days: 30)
        for device in [mac, pad] { do { try await device.sync() } catch { Issue.record("\(device.name) still can't sync: \(error)") } }
    }

    /// It writes a full version next to the one that added the iPad.
    @Test func aFullVersionNextToAnAdditionStopsNobody() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0]
        let thief = try await Thief(devices[1], vault), padID = await devices[2].id, all = try await versions(mac, thief.ring.vault)
        let withPad = try #require(all.first { $0.payload.devices.contains { $0.id == padID } }), before = try #require(all.first { $0.id == withPad.payload.parent })
        var payload = before.payload
        payload.version += 1
        payload.parent = before.id
        payload.signer = thief.id
        for _ in 0..<997 {
            let keys = PublicKeys.madeUp(), id = keys.deviceID
            payload.devices.append(.init(id: id, keys: keys, addedAt: vault.clock.now))
            payload.vaultKeys.append(.init(recipient: id, key: .init(encapsulated: Data(), ciphertext: Data())))
        }
        for attempt in 1... {
            payload.createdAt = Date(timeIntervalSince1970: Double(attempt))
            guard try Keyring.id(Wire.encode(payload)).hex < withPad.id.hex else { continue }
            let forged = try thief.sign(payload)
            #expect(Keyring.isValidChild(forged, of: before))
            try await thief.store.create(forged.name, forged.object)
            break
        }
        // Everyone makes additions again after a day.
        vault.clock.advance(days: 2)
        do { try await mac.sync() } catch { Issue.record("the Mac can't sync: \(error)") }
        do { try await mac.engine.remove(thief.id) } catch { Issue.record("the Mac can't remove it: \(error)") }
        #expect(await mac.engine.devices().contains { $0.id == thief.id } == false)
        // With the code it goes on.
        try await mac.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true)
        for _ in 0..<2 { try await mac.sync(); vault.clock.advance(days: 2) }
    }

    /// The person removes it by the ID that the list still showed.
    @Test func removingADeviceThatTookANewIDRemovesIt() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0]
        let thief = try await Thief(devices[1], vault)
        let own = try thief.takingNewID(.generate(enclave: false))
        try await thief.store.create(own.name, own.object)
        // The list still showed the first ID.
        try await mac.engine.remove(thief.id)
        #expect(await mac.engine.devices().map(\.name).contains("iPhone") == false)
    }

    /// It had five IDs, and signs a version with each.
    @Test func aRemovedDeviceAsksOnlyOnceWhateverIDsItHad() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2]
        let thief = try await Thief(devices[1], vault)
        var rings = [thief.ring], ids = [thief.id], keys = [thief.keys]
        for number in 1...4 {
            let newKeys = try PrivateKeys.generate(enclave: false), new = newKeys.id, old = ids[number - 1], ring = rings[number - 1]
            let next = try ring.child(signer: old, keys: keys[number - 1], now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, details in
                SyncEngine.remove(old, 1, &payload)
                payload.devices.append(.init(id: new, keys: newKeys.publicKeys, addedAt: vault.clock.now))
                details[new] = details[old]
            }
            try await thief.store.create(next.name, next.object)
            rings.append(next); ids.append(new); keys.append(newKeys)
        }
        try await vault.settle([mac, pad])
        try await mac.engine.remove(ids[4])
        try await vault.settle([mac, pad])
        let macID = await mac.id
        var asked = 0
        for number in 0...4 {
            let version = try rings[number].child(signer: ids[number], keys: keys[number], now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in
                SyncEngine.remove(macID, 0, &payload)
            }
            try await thief.store.create(version.name, version.object)
            if try await pad.sync().heldFor == [macID] { asked += 1; try await pad.engine.trust(macID) }
        }
        #expect(asked <= 1)
    }

    /// It takes a new ID and names a last log that it never wrote.
    @Test func aMadeUpLastLogStopsNoRecovery() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], pad = devices[2]
        let thief = try await Thief(devices[1], vault), newKeys = try PrivateKeys.generate(enclave: false), second = newKeys.id
        let own = try thief.ring.child(signer: thief.id, keys: thief.keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, details in
            SyncEngine.remove(thief.id, 1 << 40, &payload)
            payload.devices.append(.init(id: second, keys: newKeys.publicKeys, addedAt: vault.clock.now))
            details[second] = details[thief.id]
        }
        try await thief.store.create(own.name, own.object)
        try await vault.settle([mac, pad])
        try await mac.engine.remove(second)
        for _ in 0..<10 { try await vault.settle([mac, pad], rounds: 1); vault.clock.advance(days: 4) }
        // It says so for good, but nothing goes up because of that.
        #expect(try await mac.sync().behind == [thief.id])
        let snapshots = vault.store.names("snap")
        for _ in 0..<5 { try await vault.settle([mac, pad], rounds: 1); vault.clock.advance(days: 4) }
        #expect(vault.store.names("snap") == snapshots)
        let padID = await pad.id
        await #expect(throws: SyncError.incomplete) { try await mac.engine.recover(with: vault.code, keeping: [padID], keepingEdits: true) }
        try await mac.engine.recover(with: vault.code, keeping: [padID], keepingEdits: true, acceptingLosses: true)
        #expect(await mac.engine.devices().count == 2)
    }

    /// The versions of the thief's vault that `device` has.
    private func versions(_ device: TestDevice, _ vault: String) async throws -> [Keyring.Checked] {
        try await device.engine.main.keyrings(vault).values.map(Keyring.decode).sorted { $0.version < $1.version }
    }

    /// The logs that open with a key the thief gets from any version `device`
    /// has.
    private func readable(_ names: Set<String>, _ vault: TestVault, by thief: Thief, on device: TestDevice) async throws -> Set<String> {
        let rings = try await versions(device, thief.ring.vault).compactMap { try? Keyring.open($0, reader: thief.id, keys: thief.keys) }
        return names.filter { $0.hasPrefix("log/") }.filter { name in
            let inner = "log/" + name.split(separator: "/").dropFirst(2).joined(separator: "/")
            return rings.contains { (try? $0.sealer.open(vault.store.all[name]!.dropLast(Signatures.mldsaSize + Signatures.p256Size), name: inner)) != nil }
        }
    }
}
