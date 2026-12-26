import Foundation
import Testing
@testable import SyncKit

/// Calls that overlap, and the app's bookkeeping when one fails.
@Suite struct OverlapTests {
    @Test func whatChangedIsReportedUntilTheAppHandlesIt() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1], ada = entityID("person:ada")
        try await mac.set("person:ada", "name", "New")
        try await mac.sync()
        try await phone.set("person:bob", "name", "Bob")
        // The sync applies the Mac's log, and then can't write its own.
        vault.store.stop(after: 0)
        await #expect(throws: Stopped.self) { try await phone.sync() }
        vault.store.stop(after: nil)
        #expect(try await phone.value("person:ada", "name") == "New")
        try await phone.restart()
        #expect(try await phone.engine.unhandledChanges().changed.contains(ada))
        let report = try await phone.engine.sync()
        #expect(report.changed.contains(ada))
        // It changes again before the app gets to it.
        try await mac.set("person:ada", "name", "Newer")
        try await mac.sync()
        let next = try await phone.engine.sync()
        try await phone.engine.handled(report)
        #expect(try await phone.engine.unhandledChanges().changed == [ada])
        try await phone.engine.handled(next)
        #expect(try await phone.engine.unhandledChanges().changed.isEmpty)
        #expect(try await phone.engine.sync().changed.isEmpty)
        // Adding a device reads too.
        try await phone.set("person:ada", "name", "Newest")
        try await phone.sync()
        try await vault.pair(try vault.device("iPad"), via: mac)
        #expect(try await mac.engine.unhandledChanges().changed.contains(ada))
    }

    @Test func aSyncAfterAnEditSendsIt() async throws {
        let vault = TestVault(), store = HookStore(vault.store)
        let mac = try TestDevice("Mac", store, vault.clock)
        try await mac.engine.start(savedCode: vault.code)
        try await mac.set("person:a", "x", "1")
        let once = Once(), second = Box<Task<SyncReport, any Error>>()
        store.on(create: { name in
            guard name.hasPrefix("log/"), once.take() else { return }
            try await mac.set("person:b", "x", "2")
            second.value = Task { try await mac.engine.sync() }
            try await Task.sleep(for: .milliseconds(100))
        })
        try await mac.sync()
        _ = try await #require(second.value).value
        #expect(try await mac.engine.hasUnsentEdits() == false)
    }

    /// Another device writes something, and the app hears of it, while a sync
    /// runs that's past reading.
    @Test func aSyncDuringASyncReadsAgain() async throws {
        let vault = TestVault(), store = HookStore(vault.store), mac = try await vault.first()
        let phone = try TestDevice("iPhone", store, vault.clock)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        try await phone.set("person:bob", "x", "1")
        let once = Once(), later = Box<[Task<SyncReport, any Error>]>()
        store.on(create: { name in
            guard name.hasPrefix("log/"), once.take() else { return }
            try await mac.set("person:ada", "name", "Newer")
            try await mac.sync()
            later.value = (0..<3).map { _ in Task { try await phone.engine.sync() } }
            try await Task.sleep(for: .milliseconds(100))
        })
        try await phone.sync()
        // They share one.
        var reports: [SyncReport] = []
        for task in try #require(later.value) { reports.append(try await task.value) }
        #expect(reports[0].appliedLogs == 1)
        #expect(reports.allSatisfy { $0 == reports[0] })
        #expect(try await phone.value("person:ada", "name") == "Newer")
    }

    @Test func aSyncStopsWhenNobodyWaits() async throws {
        let vault = TestVault(), store = HookStore(vault.store), mac = try TestDevice("Mac", store, vault.clock)
        try await mac.engine.start(savedCode: vault.code)
        try await mac.set("person:a", "x", "1")
        store.on(create: { _ in try await Task.sleep(for: .milliseconds(200)) })
        // The first runs, and the other two share the next.
        var tasks: [Task<SyncReport, any Error>] = []
        for _ in 0..<3 {
            tasks.append(Task { try await mac.engine.sync() })
            try await Task.sleep(for: .milliseconds(20))
        }
        tasks[0].cancel()
        tasks[1].cancel()
        await #expect(throws: CancellationError.self) { try await tasks[0].value }
        _ = try await tasks[2].value
        #expect(try await mac.engine.hasUnsentEdits() == false)
    }

    /// Takes the phone up to the last step of joining, and returns the code.
    private func almostJoin(_ phone: TestDevice, via mac: TestDevice, _ vault: TestVault, keepingEdits: Bool = false) async throws -> PairingCode {
        let code = PairingCode(app: testApp.id), offered = vault.clock.now
        try await phone.engine.requestToJoin(with: code, keepingEdits: keepingEdits)
        _ = try await mac.engine.joinRequest(for: code, offeredAt: offered)
        _ = try await phone.engine.continueJoining(with: code)
        let request = try #require(try await mac.engine.joinRequest(for: code, offeredAt: offered))
        try await mac.engine.approve(request, for: code, offeredAt: offered)
        try await phone.engine.confirmJoining(with: code)
        return code
    }

    @Test func joiningTwiceAtOnceKeepsLaterEdits() async throws {
        let vault = TestVault(), mac = try await vault.first(), store = HookStore(vault.store)
        let phone = try TestDevice("iPhone", store, vault.clock)
        let code = try await almostJoin(phone, via: mac, vault), once = Once()
        store.on(get: { name in
            guard name.hasPrefix("keys/"), once.take() else { return }
            #expect(try await phone.engine.continueJoining(with: code) == .joined)
            try await phone.sync()
            try await phone.set("person:zoe", "name", "Zoe")
        })
        _ = try? await phone.engine.continueJoining(with: code)
        #expect(!once.take())
        store.on()
        try await vault.settle([phone, mac])
        #expect(try await phone.value("person:zoe", "name") == "Zoe")
        #expect(try await mac.value("person:zoe", "name") == "Zoe")
    }

    @Test func cancellingStopsAJoinThatsRunning() async throws {
        let vault = TestVault(), mac = try await vault.first(), store = HookStore(vault.store)
        let phone = try TestDevice("iPhone", store, vault.clock)
        try await phone.set("person:mine", "name", "Only here")
        let code = try await almostJoin(phone, via: mac, vault), once = Once()
        store.on(get: { name in if name.hasPrefix("keys/"), once.take() { await phone.engine.cancelJoining() } })
        _ = try? await phone.engine.continueJoining(with: code)
        #expect(!once.take())
        #expect(await phone.engine.phase == .off)
        #expect(try await phone.value("person:mine", "name") == "Only here")
    }

    /// The app keeps asking for the request while it approves it.
    @Test func approvingGoesOnWhilePolled() async throws {
        let vault = TestVault(), store = HookStore(vault.store)
        let mac = try TestDevice("Mac", store, vault.clock), phone = try vault.device("iPhone")
        try await mac.engine.start(savedCode: vault.code)
        let code = PairingCode(app: testApp.id), offered = vault.clock.now
        try await phone.engine.requestToJoin(with: code, keepingEdits: false)
        _ = try await mac.engine.joinRequest(for: code, offeredAt: offered)
        _ = try await phone.engine.continueJoining(with: code)
        let request = try #require(try await mac.engine.joinRequest(for: code, offeredAt: offered)), once = Once()
        // The first time, the connection drops before the reply.
        store.on(create: { name in if name.hasSuffix("/reply"), once.take() { throw Offline() } },
                 created: { name in if name.hasSuffix("/reply") { _ = try? await mac.engine.joinRequest(for: code, offeredAt: offered) } })
        await #expect(throws: Offline.self) { try await mac.engine.approve(request, for: code, offeredAt: offered) }
        try await mac.engine.approve(request, for: code, offeredAt: offered)
        try await phone.engine.confirmJoining(with: code)
        #expect(try await phone.engine.continueJoining(with: code) == .joined)
        #expect(await mac.engine.devices().count == 2)
    }

    /// The connection drops before or after each message of pairing went up.
    /// Whoever tries again goes on.
    @Test(arguments: [false, true]) func pairingGoesOnAfterAFailure(afterwards: Bool) async throws {
        let vault = TestVault(), stores = [HookStore(vault.store), HookStore(vault.store)]
        let mac = try TestDevice("Mac", stores[0], vault.clock), phone = try TestDevice("iPhone", stores[1], vault.clock)
        try await mac.engine.start(savedCode: vault.code)
        let failed = Box<Set<String>>()
        for store in stores {
            let fail: HookStore.Hook = { name in
                guard name.hasPrefix("pair/"), failed.value?.contains(name) != true else { return }
                failed.value = (failed.value ?? []).union([name])
                throw Offline()
            }
            if afterwards { store.on(created: fail) } else { store.on(create: fail) }
        }
        let code = PairingCode(app: testApp.id), offered = vault.clock.now
        await #expect(throws: Offline.self) { try await phone.engine.requestToJoin(with: code, keepingEdits: false) }
        try await phone.engine.requestToJoin(with: code, keepingEdits: false)
        try await phone.engine.requestToJoin(with: code, keepingEdits: false)
        var isApproved = false, progress = JoinProgress.waiting
        for _ in 0..<12 where progress != .joined {
            do {
                if !isApproved, let request = try await mac.engine.joinRequest(for: code, offeredAt: offered) {
                    try await mac.engine.approve(request, for: code, offeredAt: offered)
                    isApproved = true
                }
            } catch is Offline {}
            do {
                progress = try await phone.engine.continueJoining(with: code)
                if case .confirm = progress { try await phone.engine.confirmJoining(with: code) }
            } catch is Offline {}
        }
        #expect(progress == .joined)
        #expect(failed.value?.count == 4)
        try await vault.settle([mac, phone])
        try await expectSame([mac, phone])
    }

    /// Someone swaps the commitment, and the store can't be reached when the
    /// code is made useless. It stays useless.
    @Test func aCodeSomeoneTamperedWithNeverCountsAgain() async throws {
        let vault = TestVault(), mac = try await vault.first(), phone = try vault.device("iPhone"), thief = try vault.device("Thief")
        let code = PairingCode(app: testApp.id), offered = vault.clock.now
        try await phone.engine.requestToJoin(with: code, keepingEdits: false)
        _ = try await mac.engine.joinRequest(for: code, offeredAt: offered)
        vault.store.all[code.name("commit")] = nil
        try await thief.engine.requestToJoin(with: code, keepingEdits: false)
        vault.store.stop(after: 0)
        await #expect(throws: SyncError.untrusted("commit")) { try await mac.engine.joinRequest(for: code, offeredAt: offered) }
        vault.store.stop(after: nil)
        await #expect(throws: SyncError.codeExpired) { try await mac.engine.joinRequest(for: code, offeredAt: offered) }
    }

    /// A device from another vault joins, keeping what it has, and recovers
    /// before it has synced.
    @Test func recoveringRightAfterJoiningKeepsEverything() async throws {
        let vault = TestVault(), mac = try await vault.first(), other = try vault.device("Other"), phone = try vault.device("iPhone")
        try await other.set("person:zoe", "name", "Zoe")
        try await other.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        try await vault.pair(phone, via: other)
        let code = try await almostJoin(phone, via: mac, vault, keepingEdits: true)
        #expect(try await phone.engine.continueJoining(with: code) == .joined)
        try await phone.engine.recover(with: vault.code, keepingEdits: true, acceptingLosses: true)
        #expect(try await phone.value("person:ada", "name") == "Ada")
        #expect(try await phone.value("person:zoe", "name") == "Zoe")
    }

    /// The folder for blobs is gone while the device starts over.
    @Test func startingOverGoesOnWithoutTheBlobsFolder() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let backup = try await mac.backup()
        try await mac.set("person:ada", "x", "1")
        try await vault.settle(devices)
        try await mac.restore(backup)
        let blobs = mac.folder.appendingPathComponent("blobs")
        try FileManager.default.removeItem(at: blobs)
        try await mac.sync()
        try await mac.set("person:ada", "name", "After")
        try await vault.settle(devices)
        #expect(try await phone.value("person:ada", "name") == "After")
        #expect(try await phone.sync().rejected.isEmpty)
    }

    /// What a removed device still had to send doesn't go into its new vault.
    @Test func aNewVaultStartsWithAnEmptyOutbox() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        try await phone.set("person:x", "a", "1")
        let old = await phone.id
        vault.store.stop(after: 0)
        _ = try? await phone.sync()
        vault.store.stop(after: nil)
        try await mac.engine.remove(old)
        await #expect(throws: SyncError.removed) { try await phone.sync() }
        try await phone.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        let new = try #require(await phone.engine.state.vault)
        #expect(!vault.store.all.keys.contains { $0.contains(new) && $0.contains(old) })
        #expect(try await phone.value("person:x", "a") == "1")
    }

    @Test(arguments: [false, true]) func startingCanStop(afterwards: Bool) async throws {
        for writes in 0..<6 {
            let vault = TestVault(), mac = try vault.device("Mac")
            try await mac.set("person:ada", "name", "Ada")
            vault.store.stop(after: writes, afterwards: afterwards)
            _ = try? await mac.engine.start(savedCode: vault.code)
            vault.store.stop(after: nil)
            try await mac.restart()
            if await mac.engine.phase == .off { try await mac.engine.start(savedCode: vault.code) }
            try await mac.sync()
            try await vault.pair(try vault.device("iPhone"), via: mac)
            #expect(try await mac.value("person:ada", "name") == "Ada")
            let fresh = try vault.device("New")
            try await fresh.engine.recover(with: vault.code, keepingEdits: false)
            #expect(try await fresh.value("person:ada", "name") == "Ada")
        }
    }

    /// One of the two codes always works, and trying again finishes.
    @Test(arguments: [false, true]) func changingTheCodeCanStop(afterwards: Bool) async throws {
        for writes in 0..<5 {
            let vault = TestVault(), new = RecoveryCode(), mac = try await vault.first()
            vault.store.stop(after: writes, afterwards: afterwards)
            _ = try? await mac.engine.changeRecoveryCode(from: vault.code, to: new)
            vault.store.stop(after: nil)
            try await mac.restart()
            try await mac.engine.changeRecoveryCode(from: vault.code, to: new)
            try await mac.engine.changeRecoveryCode(from: vault.code, to: new)
            let fresh = try vault.device("New")
            await #expect(throws: SyncError.wrongCode) { try await fresh.engine.recover(with: vault.code, keepingEdits: false) }
            try await fresh.engine.recover(with: new, keepingEdits: false)
            #expect(mac.secrets.names.allSatisfy { !$0.contains("recovery") })
        }
    }

    /// The Mac can't read its new snapshot back, and the phone's replaces it.
    @Test func aSnapshotAnotherReplacedIsGivenUp() async throws {
        let vault = TestVault(), store = HookStore(vault.store)
        let mac = try TestDevice("Mac", store, vault.clock), phone = try vault.device("iPhone")
        try await mac.set("person:ada", "name", "Ada")
        try await mac.engine.start(savedCode: vault.code)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        vault.clock.advance(days: 31)
        let macID = await mac.id
        store.on(get: { name in if name.hasPrefix("snap/"), name.contains(macID) { throw ObjectStoreError.unavailable("offline") } })
        try await mac.set("person:ada", "a", "2")
        await #expect(throws: ObjectStoreError.self) { try await mac.sync() }
        #expect(await mac.engine.state.writing != nil)
        for index in 0..<66 {
            try await phone.set("person:ada", "p", "\(index)")
            try await phone.sync()
        }
        store.on()
        try await mac.sync()
        vault.clock.advance(days: 2)
        try await vault.settle([mac, phone])
        #expect(await mac.engine.state.writing == nil)
        try await expectSame([mac, phone])
    }

    @Test func anAttachedFileSurvivesASync() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0]
        let backup = try await mac.backup()
        try await mac.set("person:ada", "x", "1")
        try await vault.settle(devices)
        try await mac.restore(backup)
        // Starting over sweeps files that nothing refers to.
        let source = try mac.file(20_000_000), photo = try #require(EntityID.random(kind: "photo"))
        async let attached = mac.engine.attach(source, to: photo, as: "original")
        try await mac.sync()
        let reference = try await attached
        try await mac.sync()
        #expect(mac.engine.isOnDevice(reference))
        #expect(try await mac.engine.uploadBlobs() == 1)
    }

    @Test func aDamagedFileIsNotUploaded() async throws {
        let vault = TestVault()
        let devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], album = entityID("album:a")
        var references: [BlobReference] = []
        for index in 0..<4 { references.append(try await mac.engine.attach(mac.file(1000, seed: UInt8(index)), to: album, as: "p\(index)")) }
        references.sort { $0.description < $1.description }
        try await vault.settle(devices)
        // One is cut short, and one is gone.
        let handle = try FileHandle(forWritingTo: SyncEngine.blobFile(mac.folder, references[0].fileName))
        try handle.truncate(atOffset: 100)
        try handle.close()
        try FileManager.default.removeItem(at: SyncEngine.blobFile(mac.folder, references[1].fileName))
        await #expect(throws: SyncError.self) { try await mac.engine.uploadBlobs() }
        #expect(vault.store.names("blob").count == 2)
        #expect(try await mac.engine.evict(references[0]) == false)
        for reference in references[2...] { try await devices[1].engine.download(reference) }
    }

    /// The phone joins another vault while it uploads to its own.
    @Test func anUploadBelongsToItsVault() async throws {
        let vault = TestVault(), mac = try await vault.first(), store = HookStore(vault.store)
        let phone = try TestDevice("iPhone", store, vault.clock)
        try await phone.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        let reference = try await phone.engine.attach(phone.file(1000), to: entityID("album:a"), as: "s")
        try await phone.sync()
        let once = Once()
        store.on(create: { name in if name.hasPrefix("blob/"), once.take() { try await vault.pair(phone, via: mac, keepingEdits: true) } })
        _ = try? await phone.engine.uploadBlobs()
        store.on()
        #expect(try await phone.engine.evict(reference) == false)
        try await vault.settle([phone, mac])
        try await phone.engine.uploadBlobs()
        try await vault.settle([phone, mac])
        #expect(try await phone.engine.evict(reference))
        try await mac.engine.download(reference)
        try await phone.engine.download(reference)
    }

    @Test func cancellingOneDownloadLeavesTheOther() async throws {
        let vault = TestVault(), mac = try await vault.first(), store = HookStore(vault.store)
        let phone = try TestDevice("iPhone", store, vault.clock)
        try await vault.pair(phone, via: mac)
        let reference = try await mac.engine.attach(mac.file(2 * BlobReference.chunkSize), to: entityID("album:a"), as: "s")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        try await phone.sync()
        store.on(get: { _ in try? await Task.sleep(for: .milliseconds(80)) })
        let first = Task { try await phone.engine.download(reference) }
        try await Task.sleep(for: .milliseconds(20))
        let second = Task { try await phone.engine.download(reference) }
        try await Task.sleep(for: .milliseconds(20))
        first.cancel()
        _ = try await second.value
    }

    /// Before sync is ever set up.
    @Test func deletingWithoutAVaultFreesTheFiles() async throws {
        let mac = try TestVault().device("Mac"), photo = try #require(EntityID.random(kind: "photo"))
        let reference = try await mac.engine.attach(mac.file(1000), to: photo, as: "original")
        let kept = try await mac.engine.attach(mac.file(1000), to: entityID("person:ada"), as: "avatar")
        try await mac.engine.delete(photo)
        try await mac.restart()
        // That happens beside everything else.
        for _ in 0..<500 where mac.engine.isOnDevice(reference) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!mac.engine.isOnDevice(reference) && mac.engine.isOnDevice(kept))
    }

    @Test func aFolderOpensOnce() async throws {
        let vault = TestVault(), mac = try vault.device("Mac")
        #expect(throws: SyncError.inUse) {
            try SyncEngine(app: testApp, folder: mac.folder, store: vault.store, secrets: mac.secrets, deviceName: "Mac", deviceKind: "mac", usesEnclave: false)
        }
    }
}
