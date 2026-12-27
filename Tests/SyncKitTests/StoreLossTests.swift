import Automerge
import Foundation
import Testing
@testable import SyncKit

/// A device's own view of a store: some names are hidden from it.
final class ViewStore: ObjectStore, @unchecked Sendable {
    let base: MemoryStore
    private let lock = NSLock()
    private var hidden: @Sendable (String) -> Bool = { _ in false }
    init(_ base: MemoryStore) { self.base = base }
    func hide(_ isHidden: @escaping @Sendable (String) -> Bool = { _ in false }) { lock.withLock { hidden = isHidden } }
    private func isHidden(_ name: String) -> Bool { lock.withLock { hidden(name) } }
    func list(_ prefix: String) async throws -> [String] { try await base.list(prefix).filter { !isHidden($0) } }
    func get(_ name: String) async throws -> Data {
        if isHidden(name) { throw ObjectStoreError.notFound(name) }
        return try await base.get(name)
    }
    func create(_ name: String, _ data: Data) async throws { try await base.create(name, data) }
    func delete(_ name: String) async throws { try await base.delete(name) }
}

/// Shows the logs only from the second time on that someone lists them, as a
/// store that lags may.
private final class LateStore: ObjectStore, @unchecked Sendable {
    let base: MemoryStore
    private let lock = NSLock()
    private var hidden: Int? = nil
    init(_ base: MemoryStore) { self.base = base }
    /// How many more listings of logs lack them; `nil` for none.
    func hideLogs(for listings: Int?) { lock.withLock { hidden = listings } }
    func list(_ prefix: String) async throws -> [String] {
        let isHidden = lock.withLock {
            guard prefix.hasPrefix("log/"), let left = hidden else { return false }
            hidden = left > 1 ? left - 1 : nil
            return true
        }
        return isHidden ? [] : try await base.list(prefix)
    }
    func get(_ name: String) async throws -> Data { try await base.get(name) }
    func create(_ name: String, _ data: Data) async throws { try await base.create(name, data) }
    func delete(_ name: String) async throws { try await base.delete(name) }
}

@Suite struct StoreLossTests {
    let cloud = MemoryCloud()
    private func cloudDevice(_ name: String, _ clock: TestClock) throws -> (TestDevice, CloudKitObjectStore) {
        let store = CloudKitObjectStore(database: cloud, folder: try temporaryFolder(), secrets: MemorySecrets(), interval: 0)
        return (try TestDevice(name, store, clock), store)
    }

    /// The store loses the iPhone's last log before the Mac read it. The
    /// iPhone writes a snapshot, but nobody reads it.
    @Test func aLostLastLogComesFromTheSnapshot() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        try await phone.set("person:ada", "early", "w")
        try await vault.settle(devices)
        let old = Set(vault.store.names("log"))
        try await phone.set("person:ada", "note", "x")
        try await phone.sync()
        for name in vault.store.names("log") where !old.contains(name) { vault.store.all[name] = nil }
        for _ in 0..<15 { try await vault.settle([phone, mac], rounds: 1); vault.clock.advance(days: 3) }
        #expect(try await mac.value("person:ada", "note") == "x")
    }

    /// The same, and then the person removes the iPhone.
    @Test func aLostLastLogSurvivesTheRemoval() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        try await phone.set("person:ada", "early", "w")
        try await vault.settle(devices)
        let old = Set(vault.store.names("log"))
        try await phone.set("person:ada", "note", "x")
        try await phone.sync()
        for name in vault.store.names("log") where !old.contains(name) { vault.store.all[name] = nil }
        for _ in 0..<15 { try await vault.settle([phone, mac, pad], rounds: 1); vault.clock.advance(days: 3) }
        try await mac.engine.remove(await phone.id)
        for _ in 0..<15 { try await vault.settle([mac, pad], rounds: 1); vault.clock.advance(days: 3) }
        #expect(try await mac.value("person:ada", "note") == "x")
        #expect(try await pad.value("person:ada", "note") == "x")
        let new = try vault.device("New")
        try await vault.pair(new, via: mac)
        #expect(try await new.value("person:ada", "note") == "x")
    }

    /// The store loses what a removed iPhone wrote, and the Mac, the only one
    /// that has read it, goes back to a backup. The iPad still waits for it.
    @Test func aNewDeviceGetsWhatOnlyABackupHas() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        try await phone.set("person:ada", "phone", "1")
        try await vault.settle(devices)
        try await mac.engine.remove(await phone.id)
        let backup = try await mac.backup(), pad = try vault.device("iPad")
        try await pad.set("person:ada", "pad", "1")
        vault.store.hide { $0.hasPrefix("log/") || $0.hasPrefix("snap/") }
        try await vault.pair(pad, via: mac, keepingEdits: true)
        #expect(await pad.engine.phase == .catchingUp)
        try await mac.set("person:ada", "mac", "1")
        try await mac.sync()
        for name in vault.store.names("log") + vault.store.names("snap") { vault.store.all[name] = nil }
        vault.store.hide()
        try await mac.restore(backup)
        for _ in 0..<8 { try await vault.settle([mac, pad], rounds: 1); vault.clock.advance(days: 1.5) }
        #expect(await pad.engine.phase == .on)
        for device in [mac, pad] {
            #expect(try await device.value("person:ada", "phone") == "1")
            #expect(try await device.value("person:ada", "pad") == "1")
        }
        try await expectSame([mac, pad])
    }

    /// The same with a deletion that the iPad hasn't read.
    @Test func aDeletionThatOnlyABackupHasCounts() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone", "iPad"), mac = devices[0], phone = devices[1], pad = devices[2]
        try await phone.engine.delete(entityID("person:ada"))
        try await vault.settle([phone, mac])
        try await mac.engine.remove(await phone.id)
        let backup = try await mac.backup()
        try await mac.set("note:hello", "mac", "1")
        try await mac.sync()
        for name in vault.store.names("log") + vault.store.names("snap") { vault.store.all[name] = nil }
        try await mac.restore(backup)
        for _ in 0..<10 { try await vault.settle([mac, pad], rounds: 1); vault.clock.advance(days: 1.5) }
        for device in [mac, pad] { #expect(try await device.contents()["person:ada"] == nil) }
        try await expectSame([mac, pad])
    }

    /// The person deletes the app's data in iCloud and goes on, while the Mac
    /// hasn't read the iPhone's last edit.
    @Test func goingOnAfterClearingLosesNoEdit() async throws {
        let clock = TestClock(), vault = TestVault(), (mac, macStore) = try cloudDevice("Mac", clock), (phone, _) = try cloudDevice("iPhone", clock)
        try await mac.set("person:ada", "name", "Ada")
        try await mac.engine.start(savedCode: vault.code)
        try await phone.engine.recover(with: vault.code, keeping: [await mac.id], keepingEdits: false)
        try await phone.set("person:ada", "early", "w")
        for _ in 0..<3 { try await mac.sync(); try await phone.sync() }
        try await phone.set("person:ada", "note", "x")
        try await phone.sync()
        cloud.clear()
        await #expect(throws: CloudDataCleared.self) { try await mac.sync() }
        await #expect(throws: CloudDataCleared.self) { try await phone.sync() }
        try await macStore.startAgain()
        cloud.expireTokens()
        for _ in 0..<15 { try await phone.sync(); try await mac.sync(); clock.advance(days: 3) }
        #expect(try await mac.value("person:ada", "note") == "x")
        try await expectSame([mac, phone])
    }

    /// The same with a photo: the only device has its file.
    @Test func goingOnAfterClearingPutsPhotosBack() async throws {
        let clock = TestClock(), code = RecoveryCode(), (mac, macStore) = try cloudDevice("Mac", clock)
        try await mac.engine.start(savedCode: code)
        let reference = try await mac.engine.attach(content(1000, seed: 1), to: entityID("photo:a"), as: "original")
        try await mac.sync()
        #expect(try await mac.engine.uploadBlobs() == 1)
        cloud.clear()
        await #expect(throws: CloudDataCleared.self) { try await mac.sync() }
        try await macStore.startAgain()
        for _ in 0..<15 { try await mac.sync(); _ = try await mac.engine.uploadBlobs(); clock.advance(days: 3) }
        #expect(cloud.names.contains { $0.hasPrefix("blob/") })
        #expect(try await mac.engine.blobsToUpload().isEmpty)
        // The Mac is lost.
        let (new, _) = try cloudDevice("New", clock)
        try await new.engine.recover(with: code, keepingEdits: false)
        await #expect(throws: Never.self) { try await new.engine.download(reference) }
    }

    /// The README's way out when the code is lost. The iPhone hadn't seen yet
    /// that a photo was deleted.
    @Test func aNewVaultBringsNothingDeletedBack() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let photo = try #require(EntityID.random(kind: "photo"))
        try await mac.set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        try await mac.engine.delete(photo)
        try await mac.sync()
        try await mac.engine.remove(await phone.id)
        try await mac.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        await #expect(throws: SyncError.removed) { try await phone.sync() }
        try await vault.pair(phone, via: mac, keepingEdits: true)
        try await vault.settle(devices)
        #expect(try await mac.value(photo.description, "place") == nil)
        #expect(try await phone.value(photo.description, "place") == nil)
    }

    /// The same without a new vault, for comparison.
    @Test(arguments: [0, 0.1, 2]) func addingAgainBringsNothingDeletedBack(days: Double) async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let photo = try #require(EntityID.random(kind: "photo"))
        try await mac.set(photo.description, "place", "Rome")
        try await vault.settle(devices)
        try await mac.engine.delete(photo)
        try await mac.sync()
        try await mac.engine.remove(await phone.id)
        await #expect(throws: SyncError.removed) { try await phone.sync() }
        vault.clock.advance(days: days)
        try await mac.sync()
        try await vault.pair(phone, via: mac, keepingEdits: true)
        try await vault.settle(devices)
        #expect(try await mac.value(photo.description, "place") == nil)
    }

    /// The iPhone went back to a backup and worked offline. What it wrote goes
    /// up, and the Mac reads the later logs, and writes a snapshot, before the
    /// iPhone's app runs again.
    @Test(arguments: [false, true]) func readingPastAReplacedLogLosesNoEdit(isNatural: Bool) async throws {
        let vault = TestVault(), mac = try await vault.first(), store = SwitchStore(vault.store), phone = try TestDevice("iPhone", store, vault.clock)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        try await mac.engine.writeSnapshot()
        try await vault.settle([mac, phone])
        let backup = try await phone.backup(), then = vault.store.all
        try await phone.set("person:ada", "before", "x")
        try await phone.sync()
        try await mac.sync()
        try await mac.engine.writeSnapshot()
        for _ in 0..<2 { try await mac.sync() }
        #expect(vault.store.names("log").isEmpty)
        try await phone.restore(backup)
        store.goOffline(with: then)
        for number in 0..<2 {
            try await phone.set("doc:\(number)", "after", "y")
            try await phone.sync()
        }
        store.goOnline()
        try await mac.sync()
        if isNatural {
            for number in 0..<64 { try await mac.set("mac:a", "n", "\(number)"); try await mac.sync() }
        } else { try await mac.engine.writeSnapshot() }
        try await mac.sync()
        for _ in 0..<30 {
            for device in [phone, mac] { try await device.sync() }
            vault.clock.advance(days: 3)
        }
        #expect(try await phone.value("person:ada", "before") == "x")
        #expect(try await mac.value("doc:0", "after") == "y")
        try await expectSame([mac, phone])
    }

    /// The iPhone went back to a backup, and the store shows it late what it
    /// and the Mac wrote since, its own read marker first.
    @Test func startingOverBeforeTheOldLogShowsLosesNoEdit() async throws {
        let vault = TestVault(), mac = try await vault.first(), store = ViewStore(vault.store), phone = try TestDevice("iPhone", store, vault.clock)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        let backup = try await phone.backup(), then = Set(vault.store.all.keys), old = await phone.id
        try await phone.set("person:ada", "before", "x")
        try await phone.sync()
        try await mac.sync()
        #expect(try await mac.value("person:ada", "before") == "x")
        let since = Set(vault.store.all.keys).subtracting(then)
        try await phone.restore(backup)
        try await phone.set("doc:1", "after", "y")
        store.hide { since.contains($0) }
        _ = try? await phone.sync()
        store.hide { since.contains($0) && !($0.hasPrefix("seen/") && $0.contains(old)) }
        _ = try? await phone.sync()
        #expect(await phone.id != old)
        store.hide()
        for _ in 0..<30 {
            for device in [phone, mac] { try await device.sync() }
            vault.clock.advance(days: 3)
        }
        #expect(try await phone.value("person:ada", "before") == "x")
        #expect(try await mac.value("doc:1", "after") == "y")
        try await expectSame([mac, phone])
    }

    /// How long a device that went back waits when the store has everything.
    @Test func startingOverWithTwoHistoriesTakesNoWeek() async throws {
        let vault = TestVault(), mac = try await vault.first(), store = SwitchStore(vault.store), phone = try TestDevice("iPhone", store, vault.clock)
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        try await phone.set("doc:1", "a", "1")
        try await vault.settle([phone, mac])
        try await mac.set("doc:1", "b", "2")
        try await vault.settle([mac, phone])
        let backup = try await phone.backup(), then = vault.store.all
        try await phone.set("person:ada", "before", "x")
        try await phone.sync()
        try await mac.sync()
        try await phone.restore(backup)
        store.goOffline(with: then)
        try await phone.set("person:ada", "after", "y")
        try await phone.sync()
        store.goOnline()
        var rounds = 0, isDone = false
        while rounds < 40, !isDone {
            for device in [phone, mac] { try await device.sync() }
            vault.clock.advance(days: 0.5)
            rounds += 1
            let after = try await mac.value("person:ada", "after"), before = try await phone.value("person:ada", "before")
            isDone = after == "y" && before == "x"
        }
        #expect(rounds < 6, "\(rounds) half days")
        try await vault.settle([mac, phone])
        try await expectSame([mac, phone])
    }

    /// Two calls share one fetch of the list. Both should hear that the data
    /// was cleared.
    @Test func everyCallHearsThatDataWasCleared() async throws {
        let store = CloudKitObjectStore(database: cloud, folder: try temporaryFolder(), secrets: MemorySecrets(), interval: 0)
        try await store.create("log/a/1", Data())
        #expect(try await store.list("").count == 1)
        cloud.beforePage = {
            try await Task.sleep(for: .milliseconds(300))
            throw CloudError.cleared
        }
        let calls = (0..<2).map { _ in Task { try await store.list("") } }
        for call in calls { await #expect(throws: CloudDataCleared.self) { _ = try await call.value } }
    }

    /// A device in a vault sets up another, in the middle of everything: a
    /// photo half up, one deleted, an edit that hasn't gone out.
    @Test func aNewVaultHasEverythingOnTheDevice() async throws {
        let vault = TestVault(), devices = try await vault.devices("Mac", "iPhone"), mac = devices[0], phone = devices[1]
        let kept = EntityID.random(kind: "photo")!, gone = EntityID.random(kind: "photo")!, late = EntityID.random(kind: "photo")!
        let one = try await mac.engine.attach(content(5_000_000, seed: 1), to: kept, as: "original")
        let two = try await phone.engine.attach(content(100, seed: 2), to: gone, as: "original")
        try await vault.settle(devices)
        try await phone.engine.uploadBlobs()
        _ = try await mac.blob(two)
        let three = try await mac.engine.attach(content(100, seed: 3), to: late, as: "original")
        try await mac.engine.delete(gone)
        try await mac.set("person:ada", "note", "x")
        try await phone.set("person:ada", "phone", "y")
        try await mac.engine.start(savedCode: RecoveryCode(), besidesOthers: true)
        try await mac.engine.uploadBlobs()
        try await vault.pair(phone, via: mac, keepingEdits: true)
        for _ in 0..<8 { for device in devices { try await device.sync(); _ = try await device.engine.uploadBlobs() }; vault.clock.advance(days: 1) }
        #expect(try await phone.blob(one) == content(5_000_000, seed: 1))
        #expect(try await phone.blob(three) == content(100, seed: 3))
        for device in devices {
            #expect(try await device.value("person:ada", "note") == "x")
            #expect(try await device.value("person:ada", "phone") == "y")
            #expect(try await device.engine.blobs(of: gone).isEmpty)
        }
        try await expectSame(devices)
    }

    /// Another iCloud account is signed in, and the person wants the library there.
    @Test func anotherAccountGetsThePhotosToo() async throws {
        let clock = TestClock(), (mac, macStore) = try cloudDevice("Mac", clock)
        try await mac.engine.start(savedCode: RecoveryCode())
        _ = try await mac.engine.attach(content(1000, seed: 1), to: entityID("photo:a"), as: "original")
        try await mac.sync()
        try await mac.engine.uploadBlobs()
        cloud.signIn("grace")
        await #expect(throws: CloudAccountChanged.self) { try await mac.sync() }
        #expect(cloud.names.isEmpty)
        try await macStore.startAgain()
        for _ in 0..<15 { try await mac.sync(); _ = try await mac.engine.uploadBlobs(); clock.advance(days: 3) }
        #expect(cloud.names.contains { $0.hasPrefix("snap/") })
        #expect(cloud.names.contains { $0.hasPrefix("blob/") })
    }

    /// Right after going on, someone recovers the vault on a new device.
    @Test func theKeyringIsBackAtOnce() async throws {
        let clock = TestClock(), code = RecoveryCode(), (mac, macStore) = try cloudDevice("Mac", clock)
        try await mac.engine.start(savedCode: code)
        try await mac.set("person:ada", "name", "Ada")
        try await mac.sync()
        cloud.clear()
        try await macStore.startAgain()
        for _ in 0..<3 { try await mac.sync() }
        let (new, _) = try cloudDevice("New", clock)
        #expect(try await new.engine.vaultExists())
        await #expect(throws: Never.self) { try await new.engine.recover(with: code, keepingEdits: false) }
    }

    /// A new device may edit as soon as it has read enough, though it still
    /// means to read everything again. It deletes a photo then, and the store
    /// loses the log that has the photo.
    @Test(arguments: [false, true]) func aDeletionRightAfterJoiningCounts(isLost: Bool) async throws {
        let vault = TestVault(), mac = try await vault.first(), store = LateStore(vault.store), new = try TestDevice("New", store, vault.clock)
        try await mac.set("person:ada", "a", "1")
        try await mac.sync()
        try await new.set("person:bob", "name", "Bob")
        store.hideLogs(for: .max)
        try await vault.pair(new, via: mac, keepingEdits: true)
        #expect(await new.engine.phase == .catchingUp)
        let photo = EntityID.random(kind: "photo")!, old = Set(vault.store.names("log"))
        try await mac.set(photo.description, "place", "Rome")
        try await mac.sync()
        store.hideLogs(for: 1)
        try await new.sync()
        for _ in 0..<3 where await new.engine.phase != .on { try await new.sync() }
        try await new.engine.delete(photo)
        if isLost { for name in vault.store.names("log") where !old.contains(name) { vault.store.all[name] = nil } }
        for _ in 0..<10 { try await vault.settle([new, mac], rounds: 1); vault.clock.advance(days: 1.5) }
        for device in [mac, new] { #expect(try await device.value(photo.description, "place") == nil, "\(device.name)") }
        try await expectSame([mac, new])
    }

    /// A device whose folder goes back to while it was joining asks again for
    /// what the store lacks. It has written a read marker with that number,
    /// or others since, when it had joined.
    @Test(arguments: [false, true], [false, true]) func aDeviceThatWentBackWhileJoiningAsksAgain(hadJoined: Bool, isListed: Bool) async throws {
        let vault = TestVault(), mac = try await vault.first(), store = LateStore(vault.store), new = try TestDevice("New", store, vault.clock)
        try await mac.set("person:ada", "a", "0")
        try await mac.sync()
        try await new.set("person:bob", "name", "Bob")
        store.hideLogs(for: .max)
        try await vault.pair(new, via: mac, keepingEdits: true)
        #expect(await new.engine.phase == .catchingUp)
        let backup = try await new.backup(), id = try #require(await new.engine.state.replacing?.id)
        if hadJoined {
            store.hideLogs(for: nil)
            for value in 0..<3 {
                try await new.sync()
                try await mac.set("person:ada", "a", "\(value)")
                try await mac.sync()
            }
            #expect(await new.engine.phase == .on)
            store.hideLogs(for: .max)
        } else {
            vault.clock.advance(days: 1.1)
            try await new.sync()
        }
        let last = try #require(vault.store.names("seen/\(vaultID(vault))/\(id)").compactMap { Int($0.split(separator: "/").last ?? "") }.max())
        try await new.restore(backup)
        if !isListed { vault.store.hide { $0.contains("seen/") && $0.contains(id) } }
        for _ in 0..<2 { try await new.sync(); vault.clock.advance(days: 1.1) }
        try await new.sync()
        vault.store.hide()
        try await new.sync()
        #expect(await new.engine.phase == .catchingUp)
        // The others go by the newest one.
        #expect(await new.engine.state.rebuild?.seenNumber ?? 0 > last)
        try await mac.sync()
        #expect(await mac.engine.state.seen[id]?.body.missing?.isEmpty == false)
        store.hideLogs(for: nil)
        try await vault.settle([new, mac])
        #expect(await new.engine.phase == .on)
        // It has a new ID, as after any backup.
        #expect(await new.id != id)
        #expect(await mac.engine.devices().count == 2)
        try await expectSame([mac, new])
    }

    /// Someone put junk under the name of the marker it's about to write.
    @Test func junkDoesNotKeepANewDeviceFromAsking() async throws {
        let vault = TestVault(), mac = try await vault.first(), store = LateStore(vault.store), new = try TestDevice("New", store, vault.clock)
        try await mac.set("person:ada", "a", "0")
        try await mac.sync()
        try await new.set("person:bob", "name", "Bob")
        store.hideLogs(for: .max)
        try await vault.pair(new, via: mac, keepingEdits: true)
        let id = try #require(await new.engine.state.replacing?.id)
        vault.store.all["seen/\(vaultID(vault))/\(id)/1"] = Data([1, 2, 3])
        try await new.sync()
        vault.clock.advance(days: 1.1)
        try await new.sync()
        try await mac.sync()
        #expect(await mac.engine.state.seen[id]?.number == 2)
        store.hideLogs(for: nil)
        try await vault.settle([new, mac])
        #expect(await new.engine.phase == .on)
        #expect(await new.id == id)
        try await expectSame([mac, new])
    }

    private func vaultID(_ vault: TestVault) -> String { vault.store.names("seen").first.map { String($0.split(separator: "/")[1]) } ?? "" }

    /// The iPhone's clock is ahead, and it misses a log.
    @Test func aFastClockCausesNoSnapshotWithEverySync() async throws {
        let vault = TestVault(), mac = try await vault.first(), fast = TestClock()
        fast.advance(days: 2)
        let phone = try TestDevice("iPhone", vault.store, fast)
        func day(_ days: Double) { vault.clock.advance(days: days); fast.advance(days: days) }
        try await vault.pair(phone, via: mac)
        try await vault.settle([mac, phone])
        try await mac.set("person:ada", "a", "1")
        try await mac.sync()
        for name in vault.store.names("log") where name.contains(await mac.id) { vault.store.all[name]?[200] ^= 1 }
        try await phone.sync()
        day(1.1)
        try await phone.sync()
        var snapshots: Set<String> = []
        for _ in 0..<10 {
            try await mac.sync()
            snapshots.formUnion(vault.store.names("snap").filter { $0.hasSuffix("index") })
            day(0.1)
        }
        #expect(snapshots.count < 5, "\(snapshots.count) snapshots")
    }
}
