import Automerge
import Crypto
import Foundation
import Testing
@testable import SyncKit

@Suite struct PairingTests {
    @Test func aWrongUsedOrExpiredCodeGetsNothing() async throws {
        let vault = TestVault()
        let mac = try await vault.first(), phone = try vault.device("iPhone")
        let code = PairingCode(app: testApp.id), other = PairingCode(app: testApp.id), offered = vault.clock.now
        try await phone.set("person:mine", "name", "Mine")
        try await phone.engine.requestToJoin(with: other, keepingEdits: false)
        #expect(try await mac.engine.joinRequest(for: code, offeredAt: offered) == nil)
        #expect(try await phone.engine.continueJoining(with: other) == .waiting)
        await #expect(throws: SyncError.codeExpired) { try await mac.engine.requestToJoin(with: other, keepingEdits: false) }
        vault.clock.advance(days: 1)
        await #expect(throws: SyncError.codeExpired) { try await mac.engine.joinRequest(for: other, offeredAt: offered) }
        await #expect(throws: SyncError.codeExpired) { try await phone.engine.continueJoining(with: other) }
        #expect(await phone.engine.phase == .off)
        #expect(try await phone.value("person:mine", "name") == "Mine")
    }

    /// Someone with the code and the store puts in their own request.
    @Test func aReplacedRequestIsNoticed() async throws {
        let vault = TestVault()
        let mac = try await vault.first(), phone = try vault.device("iPhone"), attacker = try vault.device("Attacker")
        let code = PairingCode(app: testApp.id), offered = vault.clock.now
        try await phone.engine.requestToJoin(with: code, keepingEdits: false)
        #expect(try await mac.engine.joinRequest(for: code, offeredAt: offered) == nil)
        _ = try await phone.engine.continueJoining(with: code)
        for name in vault.store.names("pair") where !name.hasSuffix("/offer") { vault.store.all[name] = nil }
        try await attacker.engine.requestToJoin(with: code, keepingEdits: false)
        await #expect(throws: SyncError.untrusted("commit")) { try await mac.engine.joinRequest(for: code, offeredAt: offered) }
    }

    /// Someone with the code and the store answers the new device from a
    /// vault of their own: it doesn't join before the person has compared the
    /// numbers, and they differ.
    @Test func anotherVaultCantTakeTheNewDevice() async throws {
        let vault = TestVault(), code = PairingCode(app: testApp.id), offered = vault.clock.now
        let mac = try await vault.first(), phone = try vault.device("iPhone"), attacker = try vault.device("Attacker")
        try await attacker.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        try await phone.set("person:mine", "name", "Mine")
        try await phone.engine.requestToJoin(with: code, keepingEdits: true)
        #expect(try await attacker.engine.joinRequest(for: code, offeredAt: offered) == nil)
        guard case .confirm(let shown) = try await phone.engine.continueJoining(with: code) else { return }
        let request = try #require(try await attacker.engine.joinRequest(for: code, offeredAt: offered))
        try await attacker.engine.approve(request, for: code, offeredAt: offered)
        for _ in 0..<3 { #expect(try await phone.engine.continueJoining(with: code) == .confirm(shown)) }
        #expect(await phone.engine.phase == .off)
        await #expect(throws: SyncError.notSetUp) { try await phone.sync() }
        await phone.engine.cancelJoining()
        await #expect(throws: SyncError.notSetUp) { try await phone.engine.continueJoining(with: code) }
        #expect(await mac.engine.devices().count == 1)
    }

    /// The new device hears that the person said no on the other one, at any
    /// step after that one answered it. A missing message isn't a no.
    @Test(arguments: 0..<3) func aRefusedDeviceStopsWaiting(step: Int) async throws {
        let vault = TestVault(), code = PairingCode(app: testApp.id), offered = vault.clock.now
        let mac = try await vault.first(), phone = try vault.device("iPhone")
        try await phone.set("person:mine", "name", "Mine")
        try await phone.engine.requestToJoin(with: code, keepingEdits: true)
        #expect(try await mac.engine.joinRequest(for: code, offeredAt: offered) == nil)
        var expected = JoinProgress.waiting
        if step > 0 { expected = try await phone.engine.continueJoining(with: code) }
        if step > 1 {
            try await phone.engine.confirmJoining(with: code)
            expected = .waitingForApproval
        }
        try await mac.engine.cancelOffer(code)
        #expect(vault.store.names("pair").allSatisfy { $0.hasSuffix("/refusal") })
        vault.store.hide { $0.hasPrefix("pair/") }
        #expect(try await phone.engine.continueJoining(with: code) == expected)
        vault.store.hide()
        #expect(try await phone.engine.continueJoining(with: code) == .refused)
        #expect(vault.store.names("pair").isEmpty)
        await #expect(throws: SyncError.notSetUp) { try await phone.engine.continueJoining(with: code) }
        #expect(await phone.engine.phase == .off)
        #expect(try await phone.value("person:mine", "name") == "Mine")
        try await vault.pair(phone, via: mac, keepingEdits: true)
    }

    /// Nobody waits for an answer to a code that nobody used.
    @Test func anUnusedCodeLeavesNothing() async throws {
        let vault = TestVault(), code = PairingCode(app: testApp.id), mac = try await vault.first()
        #expect(try await mac.engine.joinRequest(for: code, offeredAt: vault.clock.now) == nil)
        try await mac.engine.cancelOffer(code)
        #expect(vault.store.names("pair").isEmpty)
    }

    /// The new device doesn't let anything be edited until it has read what
    /// the other one had, so it never edits something it doesn't know is gone.
    @Test func aNewDeviceCatchesUpBeforeItEdits() async throws {
        let vault = TestVault()
        let mac = try await vault.first(), phone = try vault.device("iPhone")
        try await mac.set("person:ada", "name", "Newest")
        try await mac.sync()
        vault.store.hide { $0.hasPrefix("log/") || $0.hasPrefix("snap/") }
        try await vault.pair(phone, via: mac)
        #expect(await phone.engine.phase == .catchingUp)
        await #expect(throws: SyncError.notReady) { try await phone.set("person:ada", "name", "Too early") }
        vault.store.hide()
        try await phone.sync()
        #expect(await phone.engine.phase == .on)
        #expect(try await phone.value("person:ada", "name") == "Newest")
    }

    @Test func twoVaultsSetUpAtOnceBecomeOne() async throws {
        let vault = TestVault()
        let mac = try await vault.first(), phone = try vault.device("iPhone")
        try await phone.set("person:grace", "name", "Grace")
        try await phone.write("note:hello", text: "Hello from the phone")
        try await phone.engine.attach(phone.file(400), to: entityID("person:grace"), as: "avatar")
        await #expect(throws: SyncError.alreadySetUp) { try await phone.engine.start(savedCode: RecoveryCode()) }
        try await phone.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        try await phone.engine.uploadBlobs()
        let one = try #require(try await mac.sync().otherVault), other = try #require(try await phone.sync().otherVault)
        #expect(one.wins != other.wins)
        try await vault.pair(phone, via: mac, keepingEdits: true)
        try await phone.engine.uploadBlobs()
        try await vault.settle([mac, phone])
        try await expectSame([mac, phone])
        #expect(try await mac.value("person:grace", "name") == "Grace")
        #expect(try await mac.value("person:ada", "name") == "Ada")
        let avatar = try #require(try await mac.engine.blobs(of: entityID("person:grace"))["avatar"])
        #expect(try await mac.blob(avatar) == content(400, seed: 1))
        #expect(await phone.engine.devices().count == 2)
    }

    /// The person lost the recovery code, and sets up another vault from a
    /// device that is in one.
    @Test func aDeviceInAVaultSetsUpAnother() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        try await phone.engine.attach(phone.file(400), to: entityID("person:ada"), as: "avatar")
        try await vault.settle(devices)
        try await phone.engine.uploadBlobs()
        await #expect(throws: SyncError.alreadySetUp) { try await mac.engine.start(savedCode: RecoveryCode()) }
        #expect(await mac.engine.devices().count == 2)
        // Not sent before the other device leaves the vault.
        try await phone.set("person:grace", "name", "Grace")
        let old = try #require(await mac.engine.devices().first { !$0.isThisDevice })
        try await mac.engine.remove(old.id)
        for blob in try await mac.engine.blobsElsewhere() { try await mac.engine.download(blob) }
        let code = RecoveryCode()
        try await mac.engine.start(savedCode: code, besidesOthers: true)
        try await mac.engine.uploadBlobs()
        #expect(await mac.engine.phase == .on)
        #expect(await mac.engine.devices().map(\.isThisDevice) == [true])
        // It left the old vault, so that one isn't a second one to join.
        #expect(try await mac.sync().otherVault == nil)
        await #expect(throws: SyncError.removed) { try await phone.sync() }
        try await vault.pair(phone, via: mac, keepingEdits: true)
        try await vault.settle(devices)
        try await expectSame(devices)
        #expect(try await mac.value("person:grace", "name") == "Grace")
        // The new code opens the new vault, with everything in it.
        let new = try vault.device("New iPhone")
        try await new.engine.recover(with: code, keepingEdits: false)
        #expect(try await new.value("person:ada", "name") == "Ada")
        let avatar = try #require(try await new.engine.blobs(of: entityID("person:ada"))["avatar"])
        #expect(try await new.blob(avatar) == content(400, seed: 1))
    }

    @Test func twoKeyringChangesAtOnceBothLand() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let pad = try vault.device("iPad"), air = try vault.device("Air")
        // The iPhone doesn't see the version that adds the iPad.
        let known = Set(vault.store.names("keys"))
        try await vault.pair(pad, via: mac)
        vault.store.hide { $0.hasPrefix("keys/") && !known.contains($0) && !$0.contains("none") }
        let code = PairingCode(app: testApp.id), offered = vault.clock.now
        try await air.engine.requestToJoin(with: code, keepingEdits: false)
        _ = try await phone.engine.joinRequest(for: code, offeredAt: offered)
        _ = try await air.engine.continueJoining(with: code)
        let request = try #require(try await phone.engine.joinRequest(for: code, offeredAt: offered))
        try await phone.engine.approve(request, for: code, offeredAt: offered)
        vault.store.hide()
        try await air.engine.confirmJoining(with: code)
        #expect(try await air.engine.continueJoining(with: code) == .joined)
        let all = [mac, phone, pad, air]
        for _ in 0..<5 { for device in all { _ = try await device.sync() } }
        for device in all { #expect(await device.engine.devices().map(\.name).sorted() == ["Air", "Mac", "iPad", "iPhone"]) }
        try await pad.set("person:ada", "name", "From the iPad")
        try await air.set("person:ada", "note", "From the Air")
        try await vault.settle(all)
        try await expectSame(all)
        #expect(try await phone.value("person:ada", "note") == "From the Air")
    }

    /// The iPhone's addition of the iPad loses. Before the iPhone makes it
    /// again, the Mac reads an edit of the iPhone's that builds on one of the
    /// iPad's. That edit isn't lost.
    @Test func whatBuildsOnADeviceAddedAgainWaitsForIt() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let known = Set(vault.store.all.keys)
        let pad = try vault.device("iPad")
        try await vault.pair(pad, via: phone)
        try await pad.set("person:ada", "note", "From the iPad")
        try await pad.sync()
        try await phone.sync()
        try await phone.set("person:ada", "note", "From the iPhone")
        try await phone.sync()
        // A version signed with the code wins against the iPad's.
        let unseen = Set(vault.store.all.keys).subtracting(known), new = try vault.device("New")
        vault.store.hide { unseen.contains($0) }
        try await new.engine.recover(with: vault.code, keeping: [await mac.id, await phone.id], keepingEdits: false, acceptingLosses: true)
        vault.store.hide()
        for _ in 0..<2 {
            try await mac.sync()
            vault.clock.advance(days: 31)
        }
        #expect(try await mac.value("person:ada", "note") == nil)
        let all = [phone, mac, new, pad]
        try await vault.settle(all, rounds: 5)
        #expect(await mac.engine.devices().count == 4)
        try await expectSame(all)
        #expect(try await mac.value("person:ada", "note") == "From the iPhone")
        #expect(try await mac.sync().rejected.isEmpty)
    }
}

@Suite struct RemovingTests {
    @Test func aRemovedDeviceReadsNothingNewAndNothingItWritesCounts() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "Old"), mac = devices[0], phone = devices[1], old = devices[2]
        try await old.set("person:old", "name", "Before")
        try await old.sync()
        // The iPhone hasn't read that when the Mac removes the device.
        let backup = vault.store.all
        try await mac.engine.remove(await old.id)
        try await mac.set("person:ada", "name", "After removal")
        try await mac.sync()
        #expect(try await phone.sync().changed.contains(entityID("person:old")))
        #expect(try await phone.value("person:old", "name") == "Before")

        // The old device goes on without having seen the removal.
        let kept = vault.store.all
        vault.store.all = backup
        try await old.set("person:ada", "late", "Not wanted")
        vault.clock.advance(days: 40)
        try await old.sync()
        vault.store.all = kept.merging(vault.store.all) { current, _ in current }
        for device in [mac, phone] { try await device.sync() }
        #expect(try await phone.value("person:ada", "name") == "After removal")
        #expect(try await phone.value("person:ada", "late") == nil)
        await #expect(throws: SyncError.removed) { try await old.sync() }
        #expect(await old.engine.phase == .removed)
        #expect(try await old.value("person:ada", "late") == "Not wanted")
        try await vault.settle([mac, phone])
        try await expectSame([mac, phone])

        // Added again with its edits, only what it wrote too late counts.
        try await mac.set("person:new", "name", "Not here before")
        try await vault.pair(old, via: phone, keepingEdits: true)
        try await vault.settle(devices)
        try await expectSame(devices)
        #expect(try await mac.value("person:ada", "late") == "Not wanted")
        #expect(try await old.value("person:new", "name") == "Not here before")
    }

    /// A device read more of the removed one's log than the one that removed
    /// it: that isn't lost.
    @Test func editsOneDeviceReadBeforeTheRemovalArePassedOn() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "Old"), mac = devices[0], phone = devices[1], old = devices[2]
        try await old.set("person:old", "name", "Late")
        let known = Set(vault.store.names("log"))
        try await old.sync()
        try await phone.sync()
        vault.store.hide { $0.hasPrefix("log/") && !known.contains($0) }
        try await mac.engine.remove(await old.id)
        #expect(try await mac.value("person:old", "name") == nil)
        vault.store.hide()
        try await vault.settle([phone, mac])
        #expect(try await mac.value("person:old", "name") == "Late")
        try await expectSame([mac, phone])
    }

    /// The same when an edit of the iPhone's builds on it: the Mac doesn't
    /// say that it has that before it does.
    @Test(arguments: [false, true]) func anEditThatBuildsOnALostOneWaitsForIt(isRemovedToo: Bool) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "Old"), mac = devices[0], phone = devices[1], old = devices[2]
        let macID = await mac.id, phoneID = await phone.id
        try await old.set("person:old", "name", "Late")
        let known = Set(vault.store.names("log"))
        try await old.sync()
        let late = Set(vault.store.names("log")).subtracting(known)
        try await phone.sync()
        try await phone.set("person:old", "phone", "123")
        try await phone.set("person:other", "name", "Other")
        try await phone.sync()
        vault.store.hide { late.contains($0) }
        try await mac.engine.remove(await old.id)
        vault.store.hide()
        try await mac.sync()
        let written = try #require(await phone.engine.state.applied[phoneID])
        #expect(await mac.engine.state.applied[phoneID] ?? 0 < written)
        #expect(await mac.engine.state.lastSeen?.applied[phoneID] != written)
        if isRemovedToo {
            // What doesn't build on it isn't lost.
            try await mac.engine.remove(phoneID)
            #expect(try await mac.value("person:other", "name") == "Other")
        } else {
            try await vault.settle([phone, mac])
            #expect(try await mac.value("person:old", "phone") == "123")
            #expect(try await mac.value("person:old", "name") == "Late")
            try await expectSame([mac, phone])
        }
        let new = try vault.device("New")
        try await vault.pair(new, via: mac)
        try await expectSame([mac, new])
        #expect(await new.engine.devices().contains { $0.id == macID })
    }

    /// The iPhone puts a log in a snapshot that doesn't count in the end. The
    /// snapshot still goes, with what was erased since.
    @Test func aSnapshotWithLogsThatDontCountGoes() async throws {
        let vault = TestVault(), photo = EntityID.random(kind: "photo")!
        let devices = try await vault.devices("Mac", "iPhone", "Old"), mac = devices[0], phone = devices[1], old = devices[2]
        try await mac.set(photo.description, "place", "Private")
        try await vault.settle(devices)
        let known = Set(vault.store.all.keys)
        try await old.set("person:old", "name", "Late")
        try await old.sync()
        vault.clock.advance(days: 31)
        try await phone.sync()
        let snapshots = Set(vault.store.names("snap"))
        #expect(!snapshots.isSubset(of: known))
        vault.store.hide { !known.contains($0) && !$0.hasPrefix("keys/") && !$0.hasPrefix("ack/") }
        // The store doesn't show the Mac what it writes either.
        _ = try? await mac.engine.remove(await old.id)
        vault.store.hide()
        try await vault.settle([phone, mac])
        #expect(await mac.engine.devices().count == 2)
        try await mac.engine.delete(photo)
        for _ in 0..<4 {
            try await vault.settle([mac, phone])
            vault.clock.advance(days: 2)
        }
        #expect(snapshots.isDisjoint(with: vault.store.names("snap")))
        #expect(try await mac.value("person:old", "name") == "Late")
        try await expectSame([mac, phone])
    }

    /// The device whose snapshot everyone relied on is removed.
    @Test func aRemovedDevicesSnapshotIsReplaced() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone")
        for round in 0..<(SyncEngine.logsBeforeSnapshot + 3) {
            try await devices[0].set("person:ada", "round", "\(round)")
            try await devices[0].sync()
        }
        try await vault.settle(devices)
        try await devices[1].engine.remove(await devices[0].id)
        let new = try vault.device("New")
        try await vault.pair(new, via: devices[1])
        try await expectSame([devices[1], new])
        #expect(vault.store.names("snap").allSatisfy { !$0.contains("nothing") })
        let gone = try #require(await devices[1].engine.keyring?.removed.first?.id)
        #expect(!vault.store.all.keys.contains { ($0.hasPrefix("snap/") || $0.hasPrefix("log/") || $0.hasPrefix("seen/")) && $0.contains(gone) })
    }
}

@Suite struct StartingOverTests {
    /// The whole folder goes back to a backup.
    @Test(arguments: [false, true]) func aDeviceWhoseDatabaseWentBackStartsOver(isFolded: Bool) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let photo = EntityID.random(kind: "photo")!, gone = EntityID.random(kind: "photo")!
        try await phone.set(gone.description, "place", "Rome")
        try await phone.sync()
        try await phone.write("note:hello", text: "Hello world, unsent.")
        let backup = try await phone.backup(), oldID = await phone.id
        try await phone.set("person:ada", "name", "After the backup")
        try await phone.engine.attach(phone.file(700), to: photo, as: "original")
        try await phone.sync()
        try await phone.engine.uploadBlobs()
        try await phone.engine.delete(gone)
        try await vault.settle(devices)
        if isFolded {
            // Its logs are gone, because a snapshot has them.
            vault.clock.advance(days: 40)
            try await mac.set("person:ada", "note", "x")
            try await vault.settle(devices)
            #expect(!vault.store.names("log").contains { $0.contains(oldID) })
        }
        try await phone.restore(backup)
        try await phone.set("person:ada", "phone", "+44")
        try await phone.write("note:new", text: "New")
        try await phone.sync()
        #expect(await phone.id != oldID)
        try await vault.settle([mac, phone])
        try await expectSame(devices)
        #expect(try await mac.value("person:ada", "name") == "After the backup")
        #expect(try await mac.value("person:ada", "phone") == "+44")
        #expect(try await mac.text("note:new") == "New")
        #expect(try await mac.engine.entities(kind: "photo") == [photo])
        #expect(await mac.engine.devices().map(\.name).sorted() == ["Mac", "iPhone"])
        // It got the blob back too, from the store.
        let original = try #require(try await phone.engine.blobs(of: photo)["original"])
        #expect(try await phone.blob(original).count == 700)
        #expect(phone.secrets.deviceKeys.count == 1)
    }

    /// The database goes back again and again, to before the device took a new
    /// ID. The new ID isn't a removal by someone else, and what it wrote stays.
    @Test(arguments: [false, true]) func aDatabaseThatGoesBackAgainStaysInTheVault(hasWritten: Bool) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let backup = try await phone.backup()
        var ids = [await phone.id]
        try await phone.set("person:ada", "name", "After the backup")
        try await phone.sync()
        for round in 0..<4 {
            try await phone.restore(backup)
            #expect(await phone.id == ids[0])
            try await phone.set("person:ada", "unsent\(round)", "Unsent")
            try await phone.sync()
            #expect(await phone.engine.phase == .on)
            ids.append(await phone.id)
            if hasWritten {
                try await phone.set("person:ada", "written\(round)", "New ID")
                try await phone.sync()
            }
        }
        #expect(ids[1] != ids[0])
        try await vault.settle([phone, mac])
        try await expectSame(devices)
        #expect(try await mac.value("person:ada", "name") == "After the backup")
        for round in 0..<4 {
            #expect(try await mac.value("person:ada", "unsent\(round)") == "Unsent")
            if hasWritten { #expect(try await mac.value("person:ada", "written\(round)") == "New ID") }
        }
        #expect(await mac.engine.devices().map(\.name).sorted() == ["Mac", "iPhone"])
    }

    /// The store didn't show what the device had sent, so it used a log
    /// number twice.
    @Test func aLogNumberUsedTwiceLosesNothing() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let backup = try await phone.backup(), known = Set(vault.store.all.keys)
        try await phone.set("person:ada", "name", "First")
        try await phone.sync()
        try await phone.restore(backup)
        vault.store.hide { !known.contains($0) && !$0.hasPrefix("keys/") }
        try await phone.set("person:ada", "phone", "Second")
        let other = await phone.id
        _ = try? await phone.sync()
        vault.store.hide()
        try await phone.sync()
        try await vault.settle(devices)
        try await expectSame(devices)
        #expect(try await mac.value("person:ada", "name") == "First")
        #expect(try await mac.value("person:ada", "phone") == "Second")
        #expect(await phone.id != other)
    }

    /// Stops at every write while a device starts over.
    @Test(arguments: [false, true]) func startingOverCanStopAnywhere(afterwards: Bool) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for count in 0..<10 {
                group.addTask {
                    let vault = TestVault()
                    let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
                    let backup = try await phone.backup()
                    try await phone.set("person:ada", "name", "After the backup")
                    try await phone.sync()
                    try await phone.restore(backup)
                    try await phone.set("person:ada", "phone", "Unsent")
                    vault.store.stop(after: count, afterwards: afterwards)
                    var wasStopped = false
                    do { try await phone.sync() } catch is Stopped { wasStopped = true }
                    vault.store.stop(after: nil)
                    try await phone.restart()
                    #expect(try await phone.value("person:ada", "phone") == "Unsent")
                    try await vault.settle([phone, mac])
                    try await expectSame(devices, "stopped at \(count)")
                    #expect(try await mac.value("person:ada", "name") == "After the backup", "stopped at \(count)")
                    #expect(try await mac.value("person:ada", "phone") == "Unsent", "stopped at \(count)")
                    #expect(await mac.engine.devices().count == 2)
                    return wasStopped
                }
            }
            var stops = 0
            for try await wasStopped in group where wasStopped { stops += 1 }
            #expect(stops > 2)
        }
    }

    /// The store shows the logs from before the backup only after the device
    /// started over: their edits still come back, in order.
    @Test func lostLogsThatShowUpLateStillCount() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let backup = try await phone.backup(), oldID = await phone.id, known = Set(vault.store.all.keys)
        for round in 1...3 {
            try await phone.set("person:ada", "lost\(round)", "\(round)")
            try await phone.sync()
        }
        let lost = vault.store.names("log").filter { $0.contains(oldID) && !known.contains($0) }
        #expect(lost.count == 3)
        try await phone.restore(backup)
        // Its marker still shows, so it knows that it went back.
        vault.store.hide { lost.contains($0) }
        try await phone.sync()
        #expect(await phone.id != oldID)
        try await vault.settle(devices)
        // The last one first: it builds on the others.
        for shown in [[lost[2]], [lost[2], lost[0]], lost] {
            vault.store.hide { lost.contains($0) && !shown.contains($0) }
            try await vault.settle(devices)
        }
        for device in devices { for round in 1...3 { #expect(try await device.value("person:ada", "lost\(round)") == "\(round)") } }
        try await expectSame(devices)
        #expect(try await mac.sync().rejected.isEmpty)
    }

    /// The folder went back to before this device took another ID, whose keys
    /// are gone.
    @Test func aCopyWithoutItsIDsKeysJoinsAsANewDevice() async throws {
        let vault = TestVault()
        let mac = try await vault.first()
        let other = try vault.device("Copy")
        try other.secrets.write(LocalKey.name, #require(try mac.secrets.read(LocalKey.name)))
        try await other.restore(mac.backup())
        #expect(await other.engine.phase == .off)
        #expect(try await other.value("person:ada", "name") == "Ada")
        try await vault.pair(other, via: mac)
        try await expectSame([mac, other])
        #expect(await mac.engine.devices().count == 2)
    }
}

@Suite struct RecoveryTests {
    @Test func theCodeBringsEverythingBack() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone")
        try await devices[1].set("person:ada", "name", "Recovered")
        try await devices[1].engine.attach(devices[1].file(900), to: entityID("person:ada"), as: "avatar")
        try await devices[1].sync()
        try await devices[1].engine.uploadBlobs()
        let fresh = try vault.device("New")
        await #expect(throws: SyncError.wrongCode) { try await fresh.engine.recover(with: RecoveryCode(), keepingEdits: false) }
        try await fresh.engine.recover(with: vault.code, keepingEdits: false)
        try await expectSame([fresh, devices[1]])
        let avatar = try #require(try await fresh.engine.blobs(of: entityID("person:ada"))["avatar"])
        #expect(try await fresh.blob(avatar).count == 900)
        // Recovering means the other devices are lost: they're removed.
        #expect(await fresh.engine.devices().map(\.name) == ["New"])
        for device in devices { await #expect(throws: SyncError.removed) { try await device.sync() } }
        // And again, from what the first recovery left.
        let second = try vault.device("Second")
        try await second.engine.recover(with: vault.code, keepingEdits: false)
        try await expectSame([fresh, second])
    }

    /// What the store doesn't show yet would be lost with the devices that
    /// recovering removes.
    @Test func recoveringWaitsForWhatTheDevicesWrote() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone")
        let known = Set(vault.store.names("log"))
        try await devices[1].set("person:ada", "name", "Newest")
        try await devices[1].sync()
        vault.store.hide { $0.hasPrefix("log/") && !known.contains($0) }
        let fresh = try vault.device("New")
        await #expect(throws: SyncError.incomplete) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        #expect(await fresh.engine.phase == .off)
        vault.store.hide()
        try await fresh.engine.recover(with: vault.code, keepingEdits: false)
        #expect(try await fresh.value("person:ada", "name") == "Newest")
    }

    @Test(arguments: [false, true]) func recoveringCanStopAnywhere(afterwards: Bool) async throws {
        for count in 0..<6 {
            let vault = TestVault()
            let mac = try await vault.first(), fresh = try vault.device("New")
            vault.store.stop(after: count, afterwards: afterwards)
            do { try await fresh.engine.recover(with: vault.code, keepingEdits: false) } catch is Stopped {}
            vault.store.stop(after: nil)
            try await fresh.restart()
            if await fresh.engine.phase != .on { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
            try await fresh.sync()
            try await expectSame([mac, fresh], "stopped at \(count)")
            #expect(await fresh.engine.devices().map(\.name) == ["New"])
        }
    }

    @Test func aChangedCodeReplacesTheOldOne() async throws {
        let vault = TestVault(), new = RecoveryCode()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0]
        await #expect(throws: SyncError.wrongCode) { try await mac.engine.changeRecoveryCode(from: RecoveryCode(), to: new) }
        try await mac.engine.changeRecoveryCode(from: vault.code, to: new)
        try await vault.settle(devices)
        #expect(mac.secrets.deviceKeys.count == 1)
        let fresh = try vault.device("New")
        await #expect(throws: SyncError.wrongCode) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        try await fresh.engine.recover(with: new, keeping: [await mac.id], keepingEdits: false)
        try await mac.sync()
        try await expectSame([mac, fresh])
        #expect(await fresh.engine.devices().count == 2)
    }

    enum Forgery: CaseIterable { case addsADevice, removesTheOthersToo, changesTheCodeToo }

    /// The code leaked, so the person changed it. Whoever has the old one, and
    /// can write to the store, puts a version next to the change.
    @Test(arguments: Forgery.allCases) func aReplacedCodeOpensNothingNew(_ forgery: Forgery) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let macID = await mac.id, before = try #require(await mac.engine.keyring)
        try await mac.engine.changeRecoveryCode(from: vault.code, to: RecoveryCode())
        try await vault.settle(devices)
        let change = try #require(await mac.engine.keyring)

        let leaked = try vault.code.keys(app: testApp.id), attacker = try PrivateKeys.generate(enclave: false), id = attacker.id
        let opened = try Keyring.open(before.checked, reader: Keyring.recoveryID, keys: leaked)
        var forged: [Keyring]
        // The lowest ID wins between versions that don't compete otherwise.
        repeat {
            forged = [try opened.child(signer: Keyring.recoveryID, keys: leaked, now: vault.clock.now, newKey: SymmetricKey(size: .bits256)) { payload, details in
                if forgery == .removesTheOthersToo { SyncEngine.remove(macID, 0, &payload) }
                payload.devices.append(.init(id: id, keys: attacker.publicKeys, addedAt: vault.clock.now))
                details[id] = .init(name: "Mac mini", kind: "mac")
            }]
        } while forged[0].id.hex > change.id.hex
        if forgery == .changesTheCodeToo {
            let own = try RecoveryCode().keys(app: testApp.id)
            forged.append(try forged[0].child(signer: Keyring.recoveryID, keys: leaked, now: vault.clock.now, newKey: SymmetricKey(size: .bits256),
                                              proof: own) { payload, details in
                payload.recovery = own.publicKeys
                SyncEngine.remove(macID, 0, &payload)
            })
        }
        for version in forged { vault.store.all["keys/\(version.vault)/\(version.version)/\(version.id.hex)"] = version.object }
        try await vault.settle(devices)
        // The phone can't tell whether the person removed the Mac.
        if forgery != .addsADevice {
            #expect(try await phone.sync().heldFor == [macID])
            try await phone.engine.trust(macID)
        }
        try await phone.set("person:ada", "note", "Written after the change")
        try await vault.settle(devices)
        try await expectSame(devices)
        for device in devices {
            #expect(await device.engine.keyring?.id == change.id)
            #expect(await device.engine.devices().count == 2)
        }
    }

    /// Two devices remove each other: only the code settles it.
    @Test func devicesThatRemovedEachOtherNeedTheCode() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1]
        let known = Set(vault.store.all.keys)
        try await mac.set("person:mac", "name", "Mac")
        try await mac.engine.remove(await phone.id)
        vault.store.hide { !known.contains($0) }
        try await phone.set("person:phone", "name", "iPhone")
        _ = try? await phone.engine.remove(await mac.id)
        vault.store.hide()
        let report = try await devices[2].sync()
        #expect(report.isKeyringDisputed)
        #expect(report.heldFor == [await mac.id, await phone.id])
        try await mac.set("person:mac", "note", "Unsent")
        try await mac.engine.recover(with: vault.code, keeping: [await devices[2].id], keepingEdits: false)
        try await devices[2].sync()
        try await vault.settle([mac, devices[2]])
        try await expectSame([mac, devices[2]])
        #expect(try await mac.value("person:mac", "note") == "Unsent")
        #expect(try await mac.value("person:mac", "name") == "Mac")
        #expect(await mac.engine.devices().map(\.name).sorted() == ["Mac", "iPad"])
        await #expect(throws: SyncError.removed) { try await phone.sync() }
    }

    /// The Mac and the iPhone, each with only itself in its list.
    private func devicesThatRemovedEachOther(_ vault: TestVault) async throws -> (mac: TestDevice, phone: TestDevice) {
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], known = Set(vault.store.all.keys)
        try await mac.engine.remove(await phone.id)
        vault.store.hide { !known.contains($0) }
        try await phone.engine.remove(await mac.id)
        vault.store.hide()
        return (mac, phone)
    }

    /// Only the code is left, so the person picks the devices to go on with.
    @Test func recoveringFromOutsideAsksForTheSide() async throws {
        let vault = TestVault(), (mac, phone) = try await devicesThatRemovedEachOther(vault)
        try await mac.set("person:mac", "name", "Mac")
        try await phone.set("person:phone", "name", "iPhone")
        #expect(try await mac.sync().isKeyringDisputed)
        #expect(try await phone.sync().isKeyringDisputed)
        let fresh = try vault.device("New")
        let sides = try await fresh.engine.keyringSides(with: vault.code)
        #expect(sides.map { $0.devices.map(\.name) }.sorted { $0[0] < $1[0] } == [["Mac"], ["iPhone"]])
        await #expect(throws: SyncError.keyringStalemate) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        let side = try #require(sides.first { $0.devices[0].name == "iPhone" })
        try await fresh.engine.recover(with: vault.code, keepingEdits: false, side: side.id)
        #expect(try await fresh.value("person:phone", "name") == "iPhone")
        #expect(try await fresh.engine.keyringSides(with: vault.code).count == 1)
        #expect(try await fresh.sync().isKeyringDisputed == false)
    }

    /// Neither deletes what the other side has while it isn't settled, and the
    /// device that enters the code loses nothing.
    @Test func nothingGoesWhileDevicesDisagree() async throws {
        let vault = TestVault(), (mac, phone) = try await devicesThatRemovedEachOther(vault), photo = entityID("album:a")
        let reference = try await phone.engine.attach(phone.file(1000), to: photo, as: "original")
        try await phone.sync()
        try await phone.engine.uploadBlobs()
        #expect(try await phone.engine.evict(reference) == false)
        for _ in 0..<3 {
            try await phone.sync()
            try await mac.sync()
            vault.clock.advance(days: 31)
        }
        #expect(vault.store.names("blob").count == 1)
        #expect(vault.store.names("snap").contains { $0.contains(vault.store.names("blob")[0].split(separator: "/")[2]) })
        let before = try await phone.contents()
        try await phone.engine.recover(with: vault.code, keepingEdits: false)
        #expect(try await phone.contents() == before)
        #expect(try await phone.engine.evict(reference))
        _ = try await phone.engine.download(reference)
    }

    /// The person changes the code on the Mac, and with the old one on the
    /// iPhone before the store shows it there.
    @Test func aCodeChangedTwiceAtOnceNeedsADeviceAddedAgain() async throws {
        let vault = TestVault(), codes = [RecoveryCode(), RecoveryCode()]
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], known = Set(vault.store.all.keys)
        try await mac.engine.changeRecoveryCode(from: vault.code, to: codes[0])
        vault.store.hide { !known.contains($0) }
        try await phone.engine.changeRecoveryCode(from: vault.code, to: codes[1])
        vault.store.hide()
        try await mac.set("person:mac", "name", "Mac")
        try await phone.set("person:phone", "name", "iPhone")
        for device in devices { #expect(try await device.sync().isKeyringDisputed) }
        let old = await phone.id
        try await vault.pair(phone, via: mac, keepingEdits: true)
        try await mac.engine.remove(old)
        try await vault.settle(devices)
        for device in devices { #expect(try await device.sync().isKeyringDisputed == false) }
        try await expectSame(devices)
        #expect(try await mac.value("person:phone", "name") == "iPhone")
        let fresh = try vault.device("New")
        await #expect(throws: SyncError.wrongCode) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
        try await fresh.engine.recover(with: codes[0], keepingEdits: false)
        #expect(try await fresh.contents() == mac.contents())
    }
}

@Suite struct BlobTests {
    private let photo = EntityID.random(kind: "photo")!

    /// While the Mac uploads, the iPhone finds what's there without asking for
    /// each file, and asks the others for the rest after a day.
    @Test func tellsWhichBlobsHaveGoneUp() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let small = try await mac.engine.attach(mac.file(10), to: photo, as: "thumb")
        let large = try await mac.engine.attach(mac.file(BlobReference.chunkSize + 1, seed: 2), to: photo, as: "original")
        try await vault.settle(devices)
        #expect(try await phone.engine.blobsInStore([small, large]) == [])
        try await mac.engine.uploadBlobs()
        // One chunk of two is not enough.
        let last = large.objectName(2), stored = try #require(vault.store.names("blob").first { $0.hasSuffix(last.dropFirst(5)) })
        vault.store.all[stored] = nil
        #expect(try await phone.engine.blobsInStore([small, large]) == [small])
        #expect(try await phone.blob(small) == content(10, seed: 1))
        // The marker asks only for the one that hasn't come.
        for _ in 0..<2 {
            vault.clock.advance(days: 1.5)
            try await vault.settle([phone, mac], rounds: 1)
            try await mac.engine.uploadBlobs()
        }
        #expect(await phone.engine.state.lastSeen?.missingBlobs == [large.description])
        #expect(try await phone.engine.blobsInStore([small, large]) == [small, large])
        #expect(try await phone.blob(large) == content(BlobReference.chunkSize + 1, seed: 2))
    }

    @Test(arguments: [0, 1, BlobReference.chunkSize, BlobReference.chunkSize + 1, 2 * BlobReference.chunkSize + 77])
    func blobsArriveWhole(size: Int) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone")
        let reference = try await devices[0].engine.attach(devices[0].file(size), to: photo, as: "original")
        #expect(reference.size == size)
        try await devices[0].sync()
        try await devices[1].sync()
        #expect(try await devices[1].engine.blobs(of: photo) == ["original": reference])
        await #expect(throws: SyncError.notUploadedYet(reference)) { try await devices[1].engine.download(reference) }
        #expect(try await devices[0].engine.evict(reference) == false)
        #expect(try await devices[0].engine.uploadBlobs() == 1)
        #expect(try await devices[0].engine.uploadBlobs() == 0)
        #expect(vault.store.names("blob").count == (reference.chunks > 1 ? reference.chunks + 1 : 1))
        let full = vault.store.all.filter { $0.key.hasPrefix("blob/") }.values.map(\.count).max() ?? 0
        #expect(full <= 4 * 1024 * 1024 + 80)
        #expect(try await devices[1].blob(reference) == content(size, seed: 1))
        // The other device could still delete it, until this one knows that it
        // read who refers to it.
        #expect(try await devices[0].engine.evict(reference) == false)
        try await vault.settle(devices)
        #expect(try await devices[0].engine.evict(reference))
        #expect(!devices[0].engine.isOnDevice(reference))
        #expect(try await devices[0].engine.blobsElsewhere() == [reference])
        #expect(try await devices[0].blob(reference) == content(size, seed: 1))
    }

    @Test func transfersGoOnWhereTheyStopped() async throws {
        let vault = TestVault(), size = 3 * BlobReference.chunkSize
        let devices = try await vault.devices("Mac", "iPhone")
        let reference = try await devices[0].engine.attach(devices[0].file(size), to: photo, as: "original")
        try await devices[0].sync()
        for (count, afterwards) in [(1, false), (0, true), (0, false)] {
            vault.store.stop(after: count, afterwards: afterwards)
            await #expect(throws: Stopped.self) { try await devices[0].engine.uploadBlobs() }
            vault.store.stop(after: nil)
            try await devices[0].restart()
        }
        try await devices[1].sync()
        await #expect(throws: SyncError.notUploadedYet(reference)) { try await devices[1].engine.download(reference) }
        try await devices[1].restart()
        #expect(try await devices[0].engine.uploadBlobs() == 1)
        #expect(try await devices[1].blob(reference) == content(size, seed: 1))
    }

    /// A power cut can leave a partial file of the right length whose bytes
    /// never reached the disk. What's good of it isn't fetched again.
    @Test(arguments: [0, 1, 2, 3]) func aDamagedPartialDownloadIsNoticed(good: Int) async throws {
        let vault = TestVault(), size = 2 * BlobReference.chunkSize + 100, whole = content(size, seed: 1)
        let devices = try await vault.devices("Mac", "iPhone"), phone = devices[1]
        let reference = try await devices[0].engine.attach(devices[0].file(size), to: photo, as: "original")
        try await devices[0].sync()
        try await devices[0].engine.uploadBlobs()
        try await phone.sync()
        let file = BlobFile(url: SyncEngine.blobFile(phone.folder, reference.fileName + ".part"), key: await phone.engine.main.key.blob(reference.keyName))
        var part = Data()
        for number in 1...3 {
            let sealed = try file.seal(whole.dropFirst((number - 1) * BlobReference.chunkSize).prefix(BlobReference.chunkSize), number: number)
            part += number <= good ? sealed : Data(count: sealed.count)
        }
        try part.write(to: file.url)
        let fetched = Set((0..<good).map { reference.objectName($0 + 1).replacingOccurrences(of: "blob/", with: "") })
        vault.store.hide { name in fetched.contains { name.hasSuffix($0) } }
        #expect(try await phone.blob(reference) == whole)
        withExtendedLifetime(devices) {}
    }

    /// Whoever holds an old vault key can seal an object, but not make it
    /// match the reference.
    @Test func aReplacedChunkIsRefused() async throws {
        let vault = TestVault(), size = 2 * BlobReference.chunkSize
        let devices = try await vault.devices("Mac", "iPhone")
        let reference = try await devices[0].engine.attach(devices[0].file(size), to: photo, as: "original")
        try await devices[0].sync()
        try await devices[0].engine.uploadBlobs()
        try await devices[1].sync()
        let sealer = try #require(await devices[0].engine.keyring?.sealer), vaultID = sealer.vault
        for number in [0, 2] {
            let name = reference.objectName(number), stored = name.replacingOccurrences(of: "blob/", with: "blob/\(vaultID)/")
            let good = try #require(vault.store.all[stored])
            vault.store.all[stored] = try sealer.seal(content(number == 0 ? 64 : BlobReference.chunkSize, seed: 9), name: name)
            await #expect(throws: SyncError.damaged(name)) { try await devices[1].engine.download(reference) }
            vault.store.all[stored] = good
        }
        #expect(try await devices[1].blob(reference) == content(size, seed: 1))
    }

    @Test func aBlobGoesOnceNothingRefersToItAnywhere() async throws {
        let vault = TestVault(), album = entityID("album:cover")
        let devices = try await vault.devices("Mac", "iPhone")
        let reference = try await devices[0].engine.attach(devices[0].file(100), to: photo, as: "original")
        try await devices[0].sync()
        try await devices[0].engine.uploadBlobs()
        try await vault.settle(devices)
        // The iPhone refers to it from another entity while the Mac deletes
        // the photo, neither knowing.
        try await devices[1].set(album.description, "blob.cover", reference.description)
        try await devices[0].engine.delete(photo)
        for _ in 0..<5 {
            try await vault.settle(devices)
            vault.clock.advance(days: 2)
        }
        #expect(vault.store.names("blob").count == 1)
        #expect(try await devices[0].engine.blobs(of: album) == ["cover": reference])
        try await devices[1].engine.download(reference)
        // Two covers at once: both stay until someone settles it.
        _ = try await devices[0].engine.attach(devices[0].file(100, seed: 2), to: album, as: "cover")
        _ = try await devices[1].engine.attach(devices[1].file(100, seed: 3), to: album, as: "cover")
        for _ in 0..<4 {
            for device in devices {
                try await device.sync()
                try await device.engine.uploadBlobs()
            }
        }
        #expect(vault.store.names("blob").count == 2)
        try await expectSame(devices)
        try await devices[0].engine.delete(album)
        try await vault.settle(devices, rounds: 4)
        #expect(vault.store.names("blob").isEmpty)
        for device in devices {
            #expect(try FileManager.default.contentsOfDirectory(atPath: device.folder.appendingPathComponent("blobs").path).isEmpty)
        }
    }

    /// The iPhone undoes a deletion after the others noted the blob as
    /// dropped. They delete it from the store before they know.
    @Test(arguments: [100, BlobReference.chunkSize + 100]) func aBlobPutBackGoesUpAgain(size: Int) async throws {
        let vault = TestVault(), album = entityID("album:cover")
        let devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let reference = try await mac.engine.attach(mac.file(size), to: album, as: "cover")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await vault.settle(devices)
        try await phone.engine.download(reference)
        try await mac.set(album.description, "blob.cover", nil)
        try await mac.sync()
        try await phone.sync()
        try await phone.set(album.description, "blob.cover", reference.description)
        #expect(try await !phone.engine.evict(reference))
        try await pad.sync()
        try await mac.sync()
        #expect(vault.store.names("blob").isEmpty)
        #expect(!mac.engine.isOnDevice(reference))
        for _ in 0..<4 {
            for device in devices {
                try await device.sync()
                try await device.engine.uploadBlobs()
            }
            #expect(phone.engine.isOnDevice(reference) || vault.store.names("blob").count == reference.objectNames.count)
            _ = try await phone.engine.evict(reference)
        }
        #expect(vault.store.names("blob").count == reference.objectNames.count)
        #expect(try await mac.blob(reference) == content(size, seed: 1))
        #expect(!phone.engine.isOnDevice(reference))
        #expect(try await phone.blob(reference) == content(size, seed: 1))
    }

    /// The same when the iPhone's database goes back afterwards, so that it
    /// reads everything again and knows of the undo only from the store.
    @Test func aBlobPutBackSurvivesStartingOver() async throws {
        let vault = TestVault(), album = entityID("album:cover")
        let devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        let reference = try await mac.engine.attach(mac.file(100), to: album, as: "cover")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await vault.settle(devices)
        try await phone.engine.download(reference)
        try await mac.set(album.description, "blob.cover", nil)
        try await mac.sync()
        try await phone.sync()
        let backup = try await phone.backup()
        try await phone.set(album.description, "blob.cover", reference.description)
        try await pad.sync()
        try await mac.sync()
        #expect(vault.store.names("blob").isEmpty)
        try await phone.sync()
        try await phone.restore(backup)
        for _ in 0..<5 {
            for device in devices {
                try await device.sync()
                try await device.engine.uploadBlobs()
            }
        }
        try await expectSame(devices)
        #expect(try await mac.blob(reference) == content(100, seed: 1))
    }

    /// A blob that only a removed device's uncounted logs refer to.
    @Test func leftoversOfARemovedDeviceGo() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone", "Old")
        let before = vault.store.all
        try await devices[0].engine.remove(await devices[2].id)
        let after = vault.store.all
        vault.store.all = before
        try await devices[2].engine.attach(devices[2].file(100), to: photo, as: "original")
        try await devices[2].sync()
        try await devices[2].engine.uploadBlobs()
        #expect(vault.store.names("blob").count == 1)
        vault.store.all = after.merging(vault.store.all) { current, _ in current }
        try await vault.settle([devices[0], devices[1]])
        #expect(vault.store.names("blob").count == 1)
        vault.clock.advance(days: 31)
        try await vault.settle([devices[0], devices[1]])
        #expect(vault.store.names("blob").isEmpty)
    }
}

@Suite struct TurningOffTests {
    /// It keeps what it has, and the others go on.
    @Test(arguments: [false, true]) func aDeviceLeavesWithWhatItHas(restarts: Bool) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let before = vault.store.all, old = await phone.id
        try await phone.engine.turnOff()
        #expect(vault.store.all == before)
        if restarts { try await phone.restart() }
        #expect(await phone.engine.phase == .off)
        #expect(await phone.engine.devices().isEmpty)
        #expect(await phone.id != old)
        #expect(await phone.engine.writer(old)?.isThisDevice == true)
        try await expectSame(devices)
        try await phone.set("person:ada", "note", "While off")
        try await mac.set("person:ada", "name", "Ada L.")
        try await mac.sync()
        await #expect(throws: SyncError.notSetUp) { try await phone.sync() }
        #expect(try await phone.value("person:ada", "name") == "Ada")
        #expect(try await phone.engine.uploadBlobs() == 0)
        #expect(await mac.engine.devices().count == 2)
    }

    /// What it hadn't sent and what it wrote meanwhile goes along, and what
    /// others deleted stays deleted.
    @Test(arguments: [false, true], [false, true]) func itComesBackWithItsEdits(isRemoved: Bool, isRecovering: Bool) async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let old = await phone.id
        try await phone.set("person:ada", "unsent", "Before")
        let person = entityID("person:ada")
        let unsent = try await phone.engine.attach(content(400, seed: 3), to: person, as: "avatar")
        try await phone.engine.turnOff()
        try await phone.set("person:ada", "note", "While off")
        try await phone.set("person:new", "name", "New")
        if isRemoved { try await mac.engine.remove(old) }
        try await mac.engine.delete(entityID("note:hello"))
        try await mac.set("person:mac", "name", "Mac's")
        try await vault.settle([mac])
        #expect(try await phone.engine.vaultExists())
        if isRecovering {
            try await phone.engine.recover(with: vault.code, keeping: [await mac.id], keepingEdits: true)
        } else { try await vault.pair(phone, via: mac, keepingEdits: true) }
        try await vault.settle(devices)
        try await phone.engine.uploadBlobs()
        try await vault.settle(devices)
        try await expectSame(devices)
        #expect(await phone.engine.phase == .on)
        #expect(try await mac.value("person:ada", "unsent") == "Before")
        #expect(try await mac.value("person:ada", "note") == "While off")
        #expect(try await mac.value("person:new", "name") == "New")
        #expect(try await phone.value("person:mac", "name") == "Mac's")
        #expect(try await phone.engine.read(entityID("note:hello")) { _ in true } == nil)
        #expect(try await mac.blob(unsent) == content(400, seed: 3))
        #expect(try await mac.sync().rejected.isEmpty)
        #expect(await mac.engine.devices().count == (isRemoved || isRecovering ? 2 : 3))
    }

    @Test func theOnlyDeviceCanStartAnotherVault() async throws {
        let vault = TestVault()
        let mac = try await vault.first()
        try await mac.engine.turnOff()
        try await mac.set("person:ada", "note", "While off")
        await #expect(throws: SyncError.alreadySetUp) { try await mac.engine.start(savedCode: RecoveryCode()) }
        try await mac.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        #expect(try await mac.sync().otherVault == nil)
        let phone = try vault.device("iPhone")
        try await vault.pair(phone, via: mac)
        try await expectSame([mac, phone])
        #expect(try await phone.value("person:ada", "note") == "While off")
    }

    @Test func itCanGoAndComeBackAgainAndAgain() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        for round in 0..<3 {
            try await phone.engine.turnOff()
            try await phone.set("person:ada", "phone\(round)", "\(round)")
            try await mac.set("person:ada", "mac\(round)", "\(round)")
            try await vault.pair(phone, via: mac, keepingEdits: true)
            try await vault.settle(devices)
            try await expectSame(devices)
            #expect(try await mac.value("person:ada", "phone\(round)") == "\(round)")
        }
    }

    @Test func onlyADeviceThatHasTheLibraryCanTurnItOff() async throws {
        let vault = TestVault()
        let mac = try vault.device("Mac")
        await #expect(throws: SyncError.notSetUp) { try await mac.engine.turnOff() }
    }
}
