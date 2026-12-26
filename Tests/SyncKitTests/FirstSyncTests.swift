import Foundation
import Testing
@testable import SyncKit

/// Turning on sync for a library that's already there.
@Suite struct FirstSyncTests {
    @Test func aVaultCanBeSetUpBeforeItsFirstSync() async throws {
        let vault = TestVault(), mac = try vault.device("Mac")
        try await mac.set("song:1", "title", "One")
        try await mac.engine.start(savedCode: vault.code, syncs: false)
        #expect(await mac.engine.phase == .on)
        #expect(vault.store.all.isEmpty)
        try await mac.set("song:2", "title", "Two")
        try await mac.sync()
        #expect(try await !mac.engine.hasUnsentEdits())
        let phone = try vault.device("iPhone")
        try await vault.pair(phone, via: mac)
        try await expectSame([mac, phone])
        #expect(try await phone.value("song:1", "title") == "One")
        #expect(try await phone.value("song:2", "title") == "Two")
    }

    /// A log has what was read for it, and the person goes on editing meanwhile.
    @Test func whatIsEditedWhileALogIsPutTogetherGoesOutLater() async throws {
        let vault = TestVault(), mac = try vault.device("Mac"), phone = try vault.device("iPhone")
        try await mac.engine.start(savedCode: vault.code)
        try await vault.pair(phone, via: mac)
        let ids = (0..<400).map { "song:\($0)" }
        for round in 0..<3 {
            for id in ids { try await mac.set(id, "round", "\(round)") }
            async let syncing = mac.sync()
            for id in ids.shuffled().prefix(60) { try await mac.set(id, "edited", "\(round)") }
            try await mac.engine.delete(entityID(ids[round]))
            _ = try await syncing
        }
        try await vault.settle([mac, phone])
        #expect(try await !mac.engine.hasUnsentEdits())
        try await expectSame([mac, phone])
        // The next round made the first two again.
        #expect(try await phone.engine.entities().count == 399)
    }

    @Test func onlyWhatWasReadCountsAsSent() async throws {
        let vault = TestVault(), mac = try vault.device("Mac")
        for number in 0..<3 { try await mac.set("song:\(number)", "title", "\(number)") }
        try await mac.engine.packAndEdit()
    }
}

extension SyncEngine {
    /// Reads three entities for a log, changes one and deletes another, then
    /// notes the three as sent.
    fileprivate func packAndEdit() async throws {
        let ids = try main.unsentIDs(), packer = try Packer(main, limit: main.merged)
        defer { packer.close() }
        main.savedMeanwhile = []
        let log = try await packer.log(of: ids[...])
        #expect(log.sent.map(\.id) == ids && log.rest.isEmpty && ids.count == 3)
        try edit(ids[0]) { try $0.put(obj: .ROOT, key: "title", value: .String("other")) }
        try delete(ids[1])
        try main.change { _ in try main.noteSent(log.sent, in: 7) }
        main.savedMeanwhile = nil
        #expect(try main.unsentIDs() == Array(ids[..<2]))
        let edited = try #require(try main.entity(ids[0])), deleted = try #require(try main.entity(ids[1])), same = try #require(try main.entity(ids[2]))
        #expect(edited.published == log.sent[0].heads && edited.sentIn == 7 && edited.isUnsent)
        #expect(deleted.marks.allSatisfy { !$0.isSent } && !deleted.marks.isEmpty)
        #expect(same.published == same.heads.raw() && same.sentIn == 7 && !same.isUnsent)
        // All of it goes out once more in a new vault.
        try main.change { _ in try main.sendEverythingAgain() }
        #expect(try main.unsentIDs() == ids)
        #expect(try ids.allSatisfy { try main.entity($0)?.published == nil })
    }
}
