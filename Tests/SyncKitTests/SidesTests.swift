import Crypto
import Foundation
import Testing
@testable import SyncKit

/// What becomes of each side when devices removed each other, and of the vault
/// when the person settles it.
@Suite struct SidesTests {
    private func added(_ vault: TestVault, _ body: () async throws -> Void) async throws -> Set<String> {
        let before = Set(vault.store.all.keys)
        try await body()
        return Set(vault.store.all.keys).subtracting(before)
    }

    /// The Mac and the iPhone remove each other. The iPad saw one side first
    /// and the Mini the other, and on both the person says that whoever was
    /// removed stays. Then the iPad adds a device, or removes one.
    /// The Mac and the iPhone are asleep from then on.
    @Test(arguments: [0, 1, 2]) func aFightWhereBothStayWritesVersionsForever(change: Int) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini", "Old")
        let mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3], all = [mini, pad, mac, phone]
        let first = try await added(vault) { try await mac.engine.remove(await phone.id); try await mini.sync() }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        try await pad.sync()
        vault.store.hide()
        for _ in 0..<3 { for device in all { for id in try await device.sync().heldFor { try await device.engine.trust(id) } } }
        if change == 1 { try await vault.pair(try vault.device("New"), via: pad) }
        if change == 2 { try await pad.engine.remove(await devices[4].id) }
        var counts: [Int] = []
        for _ in 0..<36 {
            for device in [mini, pad] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
            counts.append(vault.store.names("keys").count)
            vault.clock.advance(days: 0.1)
        }
        #expect(counts[20] == counts[35], "\(counts)")
    }

    /// The Mac adds the Studio while the iPhone adds the Mini, and the Studio
    /// removes the Mac. All go on with the iPhone's version, which lists the
    /// Mac but not the Studio, and the person says that the Mac stays.
    /// Whatever the Mac signs is void all the same.
    /// So is the new ID that it takes when its database goes back.
    @Test(arguments: [false, true]) func aDeviceWhoseVersionsAreVoidWritesNoMore(goesBack: Bool) async throws {
        for _ in 0..<30 {
            let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
            let studio = try vault.device("Studio"), mini = try vault.device("Mini")
            let first = try await added(vault) { try await vault.pair(studio, via: mac); try await studio.engine.remove(await mac.id) }
            vault.store.hide { first.contains($0) }
            try await vault.pair(mini, via: phone)
            vault.store.hide()
            guard let added = await phone.engine.keyring?.id.hex, vault.store.names("keys").first(where: { $0.contains("/4/") })?.hasSuffix(added) == true else { continue }
            var counts: [Int] = [], isDisputed = false, backup: URL?
            for round in 0..<12 {
                if goesBack, round == 2 {
                    backup = try await mac.backup()
                    try await mac.set("person:ada", "x", "1")
                }
                if round == 4, let backup { try await mac.restore(backup) }
                for device in [mac, phone, pad, mini, studio] {
                    let report = try await device.sync()
                    for id in report.heldFor { try await device.engine.trust(id) }
                    if device.name == "Mac" { isDisputed = report.isKeyringDisputed }
                }
                counts.append(vault.store.names("keys").count)
                vault.clock.advance(days: 1.5)
            }
            #expect(counts[6] == counts[11], "\(counts)")
            #expect(isDisputed)
            var versions: Set<Data?> = []
            for device in [mac, phone, pad, mini] { versions.insert(await device.engine.keyring?.id) }
            #expect(versions.count == 1)

            // The code settles it, and the Mac adds the Studio again.
            try await phone.engine.recover(with: vault.code, keeping: [await mac.id, await pad.id, await mini.id], keepingEdits: true, acceptingLosses: true)
            for _ in 0..<4 { try await vault.settle([mac, phone, pad, mini, studio], rounds: 1); vault.clock.advance(days: 1.5) }
            for device in [mac, phone, pad, mini, studio] {
                let report = try await device.sync()
                #expect(!report.isKeyringDisputed && !report.isLeftOut && report.heldFor.isEmpty, "\(device.name)")
                #expect(await device.engine.devices().count == 5, "\(device.name)")
            }
            return
        }
        Issue.record("the iPhone's version never won")
    }

    /// A stolen device removes everyone next to a version that wins, and
    /// makes it look as if a removed device had the vault key in use. A new one
    /// that nobody takes wouldn't help, so the others send no edits.
    @Test func aVoidDeviceLeavesTheKeyAlone() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPad", "iPhone"), honest = Array(devices[0..<2]), phone = devices[2]
        let thief = try await Thief(phone, vault), helper = try PrivateKeys.generate(enclave: false)
        let adding = try thief.ring.child(signer: thief.id, keys: thief.keys, now: Date()) { payload, _ in
            payload.devices.append(.init(id: helper.id, keys: helper.publicKeys, addedAt: Date()))
        }
        let removing = try adding.child(signer: thief.id, keys: thief.keys, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, _ in SyncEngine.remove(helper.id, 0, &payload) }
        let all = try thief.ring.child(signer: thief.id, keys: thief.keys, now: Date(), newKey: SymmetricKey(size: .bits256)) { payload, _ in thief.removeOthers(&payload) }
        let harmless = try thief.sibling(of: min(adding.id.hex, all.id.hex) == adding.id.hex ? adding.id : all.id, after: thief.ring, newKey: false) { _ in }
        for version in [adding, removing, all, harmless] { try await thief.store.create(version.name, version.object) }
        var counts: [Int] = []
        for _ in 0..<20 {
            for device in honest {
                let report = try await device.sync()
                for id in report.heldFor { try await device.engine.trust(id) }
            }
            counts.append(vault.store.names("keys").count)
        }
        #expect(counts[8] == counts[19], "\(counts)")
    }

    /// The Mac and the iPhone remove each other. On the iPad, the person says
    /// that both stay, and adds a device there. All three sync once a day.
    @Test(arguments: [false, true]) func aThirdDeviceThatKeepsBothWritesVersionsForever(adds: Bool) async throws {
        for _ in 0..<30 {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let first = try await added(vault) { try await mac.engine.remove(await phone.id) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        vault.store.hide()
        #expect(try await pad.sync().heldFor.count == 2)
        for id in [await mac.id, await phone.id] { try await pad.engine.trust(id) }
        try await pad.sync()
        if adds { try await vault.pair(try vault.device("New"), via: pad) }
        // The Mac and the iPhone stay where they are when the iPad's version
        // has the highest ID, one time in three.
        let siblings = vault.store.names("keys").filter { $0.contains("/4/") }.sorted()
        guard try !adds || Keyring.decode(vault.store.all[siblings.last!]!).payload.devices.count == 4 else { continue }
        var counts: [Int] = []
        for _ in 0..<20 {
            for device in devices { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
            counts.append(vault.store.names("keys").count)
            vault.clock.advance(days: 1.1)
        }
        #expect(counts[9] == counts[19], "\(counts)")
        return
        }
    }

    /// The Mac and the iPhone remove each other. The Mini follows the Mac and
    /// the iPad the iPhone, where it writes something. The Mac then has the
    /// Mini on its side.
    @Test(arguments: [false, true]) func eachSideOfAFightGoesOn(othersWrite: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini")
        let mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3], all = [mac, phone, pad, mini]
        let first = try await added(vault) { try await mac.engine.remove(await phone.id); try await mini.sync() }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        try await pad.sync()
        if othersWrite { try await pad.set("note:hello", "pad", "x"); try await pad.sync() }
        vault.store.hide()
        try await mac.set("person:ada", "mac", "x")
        for _ in 0..<8 {
            for device in all { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
            vault.clock.advance(days: 1.1)
        }
        let report = try await mac.sync(), padID = await pad.id
        #expect(report.waitingFor.isEmpty && report.heldFor.isEmpty, "waits for \(report.waitingFor == [padID] ? "the iPad" : "\(report.waitingFor)"), holds for \(report.heldFor)")
        #expect(try await mini.value("person:ada", "mac") == "x")
    }

    /// The iPhone removes the iPad and the Mac while the Mac removes the
    /// iPhone and the Mini adds a device. All others go on with the Mini's
    /// version, and the person says that everyone stays. The iPad never gets
    /// the key of the iPhone's side, but its own edits go out all the same.
    /// Which side the Mac and the iPhone follow depends on random IDs.
    @Test(arguments: 1...6) func whoeverASideRemovedGoesOnWithoutItsKey(attempt: Int) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini")
        let mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3]
        let first = try await added(vault) { try await mac.engine.remove(await phone.id) }
        vault.store.hide { first.contains($0) }
        let second = try await added(vault) {
            try await phone.engine.remove(await pad.id)
            try await phone.engine.remove(await mac.id)
            try await phone.set("person:ada", "phone", "x")
            try await phone.sync()
        }
        vault.store.hide { first.contains($0) || second.contains($0) }
        try await vault.pair(try vault.device("New"), via: mini)
        vault.store.hide()
        try await pad.set("person:ada", "pad", "x")
        var report = SyncReport()
        for _ in 0..<8 {
            for device in [mac, phone, mini, pad] {
                report = try await device.sync()
                for id in report.heldFor { try await device.engine.trust(id) }
            }
            vault.clock.advance(days: 1.1)
        }
        #expect(report.waitingFor.isEmpty && report.heldFor.isEmpty)
        #expect(report.isKeyringDisputed)
        #expect(try await mini.value("person:ada", "pad") == "x")
    }

    /// The code was changed on the Mac and the iPad at once. Each removed
    /// another device, which the other side's person lets stay.
    @Test(arguments: [false, true]) func twoCodesWriteVersionsForever(adds: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini"), known = Set(vault.store.all.keys)
        let mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3]
        try await mac.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        try await mac.engine.remove(await phone.id)
        let late = Set(vault.store.all.keys).subtracting(known)
        vault.store.hide { late.contains($0) }
        try await pad.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        try await pad.engine.remove(await mini.id)
        vault.store.hide()
        for _ in 0..<3 { for device in [mac, pad] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } } }
        if adds { try await vault.pair(try vault.device("New"), via: pad) }
        var counts: [Int] = []
        for _ in 0..<12 {
            for device in [mac, pad] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
            counts.append(vault.store.names("keys").count)
            vault.clock.advance(days: 0.1)
        }
        #expect(counts[6] == counts[11], "\(counts)")
    }

    /// The iPhone removed the Mac, went back to a backup, and wrote more
    /// under its new ID than it ever had under the old one. The iPad's person
    /// removes it.
    @Test func aRemovalNextToAFightNamesTheWrongLog() async throws {
        for _ in 0..<12 {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let old = await phone.id
        let first = try await added(vault) { try await mac.engine.remove(old) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        let backup = try await phone.backup()
        try await phone.set("person:ada", "x", "1")
        try await phone.sync()
        try await phone.restore(backup)
        for _ in 0..<3 { try await phone.sync(); try await pad.sync() }
        #expect(await phone.id != old)
        for number in 0..<8 { try await phone.set("person:ada", "n\(number)", "1"); try await phone.sync() }
        try await pad.sync()
        let wrote = await pad.engine.state.applied[old] ?? 0
        vault.store.hide()
        #expect(try await !pad.sync().heldFor.isEmpty)
        try await pad.engine.remove(await phone.id)
        for _ in 0..<6 {
            for device in [mac, pad] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
            vault.clock.advance(days: 1.5)
        }
        // Where the Mac's own removal wins, its number counts.
        let ring = try #require(await pad.engine.keyring), macs = try #require(first.first { $0.contains("/keys/") || $0.hasPrefix("keys/") })
        guard try !ring.checked.payload.removed.contains(#require(try Keyring.decode(vault.store.all[macs]!).payload.removed.first)) else { continue }
        let entry = try #require(ring.removed.first { $0.id == old })
        #expect(entry.lastLog <= wrote, "names log \(entry.lastLog) of \(wrote)")
        for device in [mac, pad] { #expect(try await device.sync().behind.isEmpty, "\(device.name)") }
        let new = try vault.device("New")
        do { try await new.engine.recover(with: vault.code, keeping: [await mac.id, await pad.id], keepingEdits: true) } catch { Issue.record("recover: \(error)") }
        return
        }
    }

    /// The iPad took a new ID on the iPhone's side of a fight, and everyone
    /// there followed. The Mini's person then removes the iPhone.
    @Test(arguments: [1, 2, 3]) func aNewIDIsLostWhenAFightIsSettled(rounds: Int) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini")
        let mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3], old = await pad.id
        let first = try await added(vault) { try await mac.engine.remove(await phone.id) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        try await pad.sync()
        let backup = try await pad.backup()
        try await pad.set("person:ada", "x", "1")
        try await pad.sync()
        try await pad.restore(backup)
        for _ in 0..<rounds { for device in [pad, phone, mini] { try await device.sync() } }
        #expect(await pad.id != old)
        vault.store.hide()
        #expect(try await mini.sync().heldFor == [await phone.id])
        try await mini.engine.remove(await phone.id)
        var isLeftOut = false
        for _ in 0..<10 {
            for device in [mac, pad, mini] {
                let report = try await device.sync()
                for id in report.heldFor { try await device.engine.trust(id) }
                if device === pad { isLeftOut = report.isLeftOut }
            }
            vault.clock.advance(days: 1.5)
        }
        #expect(!isLeftOut)
        #expect(await mini.engine.devices().contains { $0.name == "iPad" })
        let padID = await pad.id
        #expect(await mini.engine.devices().contains { $0.id == padID })
    }

    // MARK: The key ID of a version that lost

    /// The Mac and the iPad both remove the stolen iPhone, while the iPad adds
    /// a new device, and the Mac's version loses. The iPhone then writes a
    /// void version that removes everyone and has the Mac's key ID, which is
    /// in plain view.
    @Test(arguments: [false, true]) func aVoidVersionWithTheKeyIDOfAnotherKeepsThatKeyBack(thiefActs: Bool) async throws {
        for _ in 0..<12 {
            let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
            let parent = try #require(await mac.engine.keyring).id
            let new = try vault.device("New")
            var stolen: Thief?
            let late = try await added(vault) {
                try await vault.pair(new, via: pad)
                try await phone.sync()
                stolen = try await Thief(phone, vault)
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
                let thief = try #require(stolen)
                let made = try thief.ring.child(signer: thief.id, keys: thief.keys, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, _ in
                    thief.removeOthers(&payload)
                }
                var payload = made.payload
                payload.keyID = lost.payload.keyID
                let forged = try thief.sign(payload)
                #expect(Keyring.isValidChild(forged, of: thief.ring.checked))
                try await thief.store.create(forged.name, forged.object)
            }
            vault.store.hide()
            var asked: [String] = []
            for _ in 0..<10 {
                for device in [mac, pad, new] { for id in try await device.sync().heldFor { asked.append(device.name); try await device.engine.trust(id) } }
                vault.clock.advance(days: 1.5)
            }
            try await new.set("person:ada", "fromNew", "x")
            try await vault.settle([mac, pad, new])
            #expect(try await mac.value("person:ada", "fromNew") == "x")
            #expect(try await new.value("person:ada", "note") == "Under the key that lost")
            for device in [mac, pad, new] {
                let report = try await device.sync()
                #expect(report.waitingFor.isEmpty && !report.isWaiting && report.behind.isEmpty, "\(device.name) waits for \(report.waitingFor), asked \(asked)")
            }
            return
        }
    }

    // MARK: Removing while starting over

    /// The iPhone's snapshot covered the Mac's logs, which are gone from the
    /// store since. Then the Mac goes back to a backup from before them, and
    /// the store shows the iPhone's last log late. The person removes the lost
    /// iPhone before or after that.
    @Test(arguments: [false, true]) func removingWhileStartingOverLosesOwnEdits(removesEarly: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let backup = try await mac.backup(), macID = await mac.id
        for number in 0..<3 {
            try await mac.set("person:ada", "m\(number)", "1")
            try await mac.sync()
        }
        vault.clock.advance(days: 31)
        for _ in 0..<3 { try await phone.sync(); try await mac.sync() }
        let gone = vault.store.names("log").filter { $0.contains("/\(macID)/") }
        let snapshots = vault.store.names("snap").filter { $0.hasSuffix("index") }
        try #require(gone.isEmpty && snapshots.count == 1 && !snapshots[0].contains(macID), "\(gone) \(snapshots)")
        try await phone.set("note:hello", "phone", "1")
        let late = try await added(vault) { try await phone.sync() }.filter { $0.hasPrefix("log/") }
        try await mac.sync()
        try await mac.set("person:ada", "last", "1")
        try await mac.sync()
        try await mac.restore(backup)
        vault.store.hide { late.contains($0) }
        #expect(try await mac.sync().isWaiting)
        if !removesEarly {
            vault.store.hide()
            for _ in 0..<2 { try await mac.sync() }
        }
        try await mac.engine.remove(await phone.id)
        vault.store.hide()
        for _ in 0..<10 { try await mac.sync(); vault.clock.advance(days: 1) }
        for name in ["m0", "m1", "m2", "last"] { #expect(try await mac.value("person:ada", name) == "1", "\(name)") }
        // Its late log may be lost, but not what the store had in its snapshot.
        if !removesEarly { #expect(try await mac.value("note:hello", "phone") == "1") }
    }

    // MARK: Keys that a removal next to a fight gives away

    /// The iPhone removes the Mac, which has removed the iPhone. Before the
    /// others know, the iPad and the Mini both remove the stolen Watch at once
    /// and write under the keys of both versions. The iPad's person then
    /// removes the iPhone, next to all that.
    @Test func aRemovalNextToAFightGivesKeysToARemovedDevice() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini", "Watch")
        let mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3], watch = devices[4]
        let stolen = await watch.id, stolenKeys = try #require(await watch.engine.keys)
        let first = try await added(vault) { try await mac.engine.remove(await phone.id) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        try await pad.sync()
        try await mini.sync()
        // Each writes under the key of its own version.
        let pads = try await added(vault) {
            try await pad.engine.remove(stolen)
            try await pad.set("person:ada", "pad", "After the removal")
            try await pad.sync()
        }
        vault.store.hide { first.contains($0) || pads.contains($0) }
        let minis = try await added(vault) {
            try await mini.engine.remove(stolen)
            try await mini.set("person:ada", "mini", "After the removal")
            try await mini.sync()
        }
        vault.store.hide { first.contains($0) }
        for _ in 0..<3 { for device in [pad, mini] { try await device.sync() } }
        #expect(await !pad.engine.devices().contains { $0.id == stolen })
        vault.store.hide()
        try await pad.sync()
        let known = Set(vault.store.names("keys"))
        try await pad.engine.remove(await phone.id)
        for name in Set(vault.store.names("keys")).subtracting(known) {
            guard let opened = try? Keyring.open(Keyring.decode(vault.store.all[name]!), reader: stolen, keys: stolenKeys) else { continue }
            for log in pads.union(minis) where log.hasPrefix("log/") {
                let inner = "log/" + log.split(separator: "/").dropFirst(2).joined(separator: "/")
                let sealed = vault.store.all[log]!.dropLast(Signatures.mldsaSize + Signatures.p256Size)
                #expect(throws: (any Error).self, "it reads a log from after its removal") { try opened.sealer.open(sealed, name: inner) }
            }
        }
    }

    /// The Mac and the iPhone removed each other. The Mini, which has nothing
    /// to do with that, added a device and removed another on the iPhone's
    /// side. Then the Mini is lost, and the iPad's person removes it.
    @Test(arguments: [false, true]) func removingABystanderUndoesWhatItDid(isFight: Bool) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad", "Mini", "Watch")
        let mac = devices[0], phone = devices[1], pad = devices[2], mini = devices[3], new = try vault.device("New")
        var first: Set<String> = []
        if isFight {
            first = try await added(vault) { try await mac.engine.remove(await phone.id) }
            let hidden = first
            vault.store.hide { hidden.contains($0) }
            try await phone.engine.remove(await mac.id)
        }
        try await mini.sync()
        try await vault.pair(new, via: mini)
        try await mini.engine.remove(await devices[4].id)
        for _ in 0..<3 { for device in [phone, pad, mini, new] { try await device.sync() } }
        vault.store.hide()
        for device in [pad, new] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
        try await pad.engine.remove(await mini.id)
        for _ in 0..<6 {
            for device in [pad, new] { for id in try await device.sync().heldFor { try await device.engine.trust(id) } }
            vault.clock.advance(days: 1.5)
        }
        let names = Set(await pad.engine.devices().map(\.name))
        #expect(names.contains("New"), "\(names)")
        #expect(!names.contains("Watch"), "\(names)")
        #expect(try await !new.sync().isLeftOut)
    }

    /// The iPad took a new ID on the iPhone's side of a fight. Then its person
    /// removes the iPhone, which stays part of that side, and enters the code.
    @Test func theCodeSettlesItAfterANewID() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let first = try await added(vault) { try await mac.engine.remove(await phone.id) }
        vault.store.hide { first.contains($0) }
        try await phone.engine.remove(await mac.id)
        try await pad.sync()
        let backup = try await pad.backup()
        try await pad.set("person:ada", "x", "1")
        try await pad.sync()
        try await pad.restore(backup)
        for _ in 0..<2 { for device in [pad, phone] { try await device.sync() } }
        vault.store.hide()
        #expect(try await pad.sync().heldFor.contains(await phone.id))
        try await pad.engine.remove(await phone.id)
        try await pad.sync()
        let common = try #require(try await pad.engine.keyringSides(with: vault.code).first).onEverySide
        #expect(common.isDisjoint(with: [await mac.id, await phone.id]))
        try await pad.engine.recover(with: vault.code, keepingEdits: true)
        // The Mac is added again.
        await #expect(throws: SyncError.removed) { try await mac.sync() }
        try await vault.pair(mac, via: pad, keepingEdits: true)
        try await vault.settle([mac, pad])
        for device in [mac, pad] { #expect(Set(await device.engine.devices().map(\.name)) == ["Mac", "iPad"], "\(device.name)") }
        #expect(await mac.engine.keyring?.id == pad.engine.keyring?.id)
    }

    // MARK: Sides

    /// C added a device, and then removed D, while D added one. A removed C on
    /// top of C's first version, and again on top of D's. C stays with its own
    /// version, but the recovery code doesn't offer that one.
    @Test func theCodeOpensEverySideThatADeviceFollows() throws {
        func version(on parent: Keyring.Checked?, by signer: String, _ change: (inout Keyring.Payload) -> Void) -> Keyring.Checked {
            let keys = PublicKeys(agreement: Data("code".utf8), mldsa: Data(), p256: Data())
            var payload = parent?.payload ?? Keyring.Payload(format: 1, app: "", vault: "", version: 0, parent: Data(), signer: "", createdAt: Date(timeIntervalSince1970: 0),
                                                             devices: [], removed: [], recovery: keys, keyID: Data(), vaultKeys: [], earlier: [], details: Data())
            payload.version += 1; payload.parent = parent?.id ?? Data(); payload.signer = signer
            change(&payload)
            return .init(payload: payload, signed: .init(payload: Data(UUID().uuidString.utf8), signatures: .init(mldsa: Data(), p256: Data())), object: Data())
        }
        func entry(_ id: String) -> Keyring.Device { .init(id: id, keys: PublicKeys(agreement: Data(id.utf8), mldsa: Data(), p256: Data()), addedAt: Date(timeIntervalSince1970: 0)) }
        for _ in 0..<40 {
            let first = version(on: nil, by: "a") { $0.devices = ["a", "b", "c", "d"].map(entry) }
            let c1 = version(on: first, by: "c") { $0.devices.append(entry("e")) }
            let d1 = version(on: first, by: "d") { $0.devices.append(entry("f")) }
            let c2 = version(on: c1, by: "c") { SyncEngine.remove("d", 0, &$0) }
            let a1 = version(on: c1, by: "a") { SyncEngine.remove("c", 0, &$0) }
            let a2 = version(on: d1, by: "a") { SyncEngine.remove("c", 0, &$0) }
            let tree = KeyringTree([first, c1, d1, c2, a1, a2], acks: [:])
            guard case .follow(let choice)? = tree.outcome(following: c2.id), choice.version.id == c2.id else { continue }
            #expect(tree.sides().map(\.id).contains(c2.id), "\(tree.sides().map(\.payload.signer))")
        }
    }
}
