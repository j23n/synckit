import Foundation
@testable import SyncKit
import Testing
@testable import SyncKitUI

@MainActor
struct ModelTests {
    let place = TestPlace()

    @Test func aFullICloudIsACard() async throws {
        let mac = try await place.first()
        try await mac.service.engine.attach(Data(repeating: 7, count: 400), to: try await mac.service.add("Photo"), as: "file")
        mac.store.fail(ObjectStoreError.unavailable(CloudKitObjectStore.storageFull))
        await mac.model.sync()
        #expect(mac.cards == ["full"])
        #expect(mac.model.cards[0].text.hasPrefix("1 file can’t go up."))
        #expect(mac.model.badge == 1)
        mac.store.fail(nil)
        await mac.model.perform(.syncNow)
        try await until { mac.model.status.transfers.uploadsLeft == 0 }
        #expect(mac.cards.isEmpty)
    }

    @Test(arguments: ["Offline", CloudKitObjectStore.storageFull])
    func aTroubleEndsWhileFilesStillGoUp(_ reason: String) async throws {
        let mac = try await place.first()
        try await mac.service.engine.attach(Data(repeating: 7, count: 400), to: try await mac.service.add("Photo"), as: "file")
        let video = try await mac.service.engine.attach(Data(repeating: 8, count: 4000), to: try await mac.service.add("Video"), as: "file")
        mac.store.held = "blob/"
        await mac.model.sync()
        mac.store.fail(ObjectStoreError.unavailable(reason))
        mac.store.held = nil
        try await until { mac.model.status.transferTrouble != nil }
        // Then the photo goes up, and the video takes long.
        mac.store.held = video.id
        mac.store.fail(nil)
        await mac.model.sync()
        try await until { mac.model.status.transferTrouble == nil && mac.model.transfers.uploadsLeft == 1 }
        #expect(mac.cards.isEmpty)
        #expect(mac.model.headline?.kind == .busy && mac.model.headline?.title == "1 file left to upload")
        mac.store.held = nil
        try await until { mac.model.headline?.title == "Up to date" }
    }

    @Test func offlineIsNoCard() async throws {
        let mac = try await place.first()
        mac.store.fail(ObjectStoreError.unavailable("No connection"))
        await mac.model.sync()
        #expect(mac.cards.isEmpty)
        #expect(mac.model.headline?.kind == .waits)
        #expect(mac.model.headline?.title == "Changes wait on this Mac")
        #expect(mac.model.headline?.detail == "No connection. It’s tried again by itself.")
    }

    @Test(arguments: ["cleared", "account"])
    func aChangeInICloudIsAskedAbout(_ id: String) async throws {
        let mac = try await place.first()
        mac.store.fail(id == "cleared" ? CloudDataCleared() : CloudAccountChanged())
        await mac.model.sync()
        #expect(mac.cards == [id])
        #expect(mac.model.isPaused)
        #expect(mac.service.startedAgain == 0)
        await mac.model.perform(.startAgain)
        #expect(mac.service.startedAgain == 1)
        #expect(mac.cards.isEmpty)
    }

    @Test func anotherAccountBeforeSyncIsOnIsNoQuestion() async throws {
        let phone = try place.device("iPhone")
        phone.store.fail(CloudAccountChanged())
        await phone.model.start()
        #expect(phone.service.startedAgain == 1)
        #expect(phone.model.foundLibrary == false)
    }

    @Test func withoutAStoreNothingIsOffered() async throws {
        let phone = try place.device("iPhone")
        try await phone.service.add("Milk")
        phone.service.lacksStore = true
        await phone.model.start()
        #expect(!phone.model.offersSync && phone.cards.isEmpty)
        #expect(phone.model.foundLibrary == nil)
    }

    @Test func notNowHidesTheOfferForAMonth() async throws {
        let phone = try place.device("iPhone")
        await phone.model.start()
        #expect(!phone.model.offersSync)
        try await phone.service.add("Milk")
        await phone.model.sync()
        #expect(phone.model.offersSync)
        phone.model.hideOffer()
        #expect(!phone.model.offersSync)
        place.clock.advance(days: 29)
        #expect(!phone.model.offersSync)
        place.clock.advance(days: 2)
        #expect(phone.model.offersSync)
    }

    @Test func whatCameBackCanBeKeptOrDeleted() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        let milk = try await mac.service.add("Milk"), bread = try await mac.service.add("Bread")
        await mac.model.sync()
        try await place.pair(phone, via: mac)
        for id in [milk, bread] {
            try await mac.service.engine.delete(id)
            try await phone.service.rename(id, "Changed")
        }
        await phone.model.sync()
        await mac.model.sync()
        #expect(Set(mac.cards) == ["returned/\(milk)", "returned/\(bread)"])
        #expect(mac.model.cards.first?.title == "“Changed” is back")
        #expect(mac.model.cards.first?.text == "It was deleted on “Mac”, but changed on “iPhone” meanwhile.")
        await mac.model.perform(.keepEntities([milk]))
        await mac.model.perform(.deleteEntities([bread]))
        #expect(mac.cards.isEmpty)
        #expect(try await mac.service.engine.entities().contains(milk))
        #expect(try await !mac.service.engine.entities().contains(bread))
    }

    @Test func manyThatCameBackShareACard() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        var ids: [EntityID] = []
        for title in ["Tea", "Milk", "Bread", "Eggs"] { ids.append(try await mac.service.add(title)) }
        await mac.model.sync()
        try await place.pair(phone, via: mac)
        for id in ids {
            try await mac.service.engine.delete(id)
            try await phone.service.rename(id, try #require(await phone.service.title(id)) + " 2")
        }
        await phone.model.sync()
        await mac.model.sync()
        #expect(mac.cards == ["returned"] && mac.model.badge == 1)
        let card = try #require(mac.model.cards.first)
        #expect(card.title == "4 things you deleted are back")
        #expect(card.text.contains("“Bread 2”") && card.text.contains("“Eggs 2”") && card.text.contains("2 more were deleted"))
        #expect(await mac.model.perform(.showReturned) == .returned)
        #expect(mac.model.returnedItems.map(\.title) == ["“Bread 2”", "“Eggs 2”", "“Milk 2”", "“Tea 2”"])
        // Few enough for a card each again.
        await mac.model.perform(.deleteEntities([ids[0]]))
        #expect(mac.cards.count == 3)
        await mac.model.perform(.keepEntities(Array(ids.dropFirst())))
        #expect(mac.cards.isEmpty)
        #expect(try await mac.service.titles() == ["Bread 2", "Eggs 2", "From Mac", "Milk 2"])
    }

    @Test func aStepThatJoinsKeepsItsSheet() async throws {
        let phone = try place.device("iPhone")
        await phone.model.start()
        await phone.model.holdingPhase {
            phone.service.shownPhase = .catchingUp
            await phone.model.refresh()
            #expect(!phone.model.isGettingLibrary)
        }
        await phone.model.refresh()
        #expect(phone.model.isGettingLibrary)
    }

    @Test func theLoopHurriesOnceThisDeviceJoined() async throws {
        let phone = try place.device("iPhone")
        phone.store.fail(ObjectStoreError.unavailable("No connection"))
        phone.model.setActive(true)
        try await until { phone.service.failures.count == 1 && !phone.model.isSyncing }
        phone.service.shownPhase = .catchingUp
        await phone.model.changedVault(joined: true)
        // One from the step itself and two from the loop, which would sleep
        // for a minute otherwise.
        try await until { phone.service.failures.count >= 4 }
        phone.model.setActive(false)
    }

    @Test func aPushWaitsForTheFiles() async throws {
        let mac = try await place.first()
        try await mac.service.engine.attach(Data(repeating: 7, count: 400), to: try await mac.service.add("Photo"), as: "file")
        await mac.model.syncWithFiles()
        #expect(mac.model.transfers.uploadsLeft == 0)
        #expect(try await mac.service.engine.blobsToUpload().isEmpty)
    }

    @Test func theAppHearsOfWhatFailed() async throws {
        let mac = try await place.first()
        #expect(mac.model.headline?.kind == .good)
        #expect(mac.service.failures.isEmpty)
        mac.store.fail(ObjectStoreError.unavailable("No connection"))
        await mac.model.sync()
        #expect(mac.service.failures.first == .sync)
        mac.store.fail(nil)
        await mac.model.sync()
        #expect(mac.model.headline?.kind == .good)
        let phone = try place.device("iPhone")
        phone.store.fail(ObjectStoreError.unavailable("No connection"))
        await phone.model.sync()
        #expect(phone.service.failures == [.sync])
        #expect(phone.model.headline == nil)
    }

    @Test func devicesThatRemovedEachOtherAreAskedAbout() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone"), pad = try place.device("iPad", kind: "ipad")
        try await place.pair(phone, via: mac)
        try await place.pair(pad, via: mac)
        for device in [mac, phone, pad] { await device.model.sync() }
        let macID = try #require(mac.model.status.devices.first?.id), phoneID = try #require(phone.model.status.devices.first?.id)
        // Neither sees yet what the other does.
        try await phone.store.lag()
        #expect(await mac.model.remove(phoneID))
        #expect(await phone.model.remove(macID))
        phone.store.catchUp()
        await pad.model.sync()
        #expect(Set(pad.cards) == ["held/" + macID, "held/" + phoneID])
        #expect(pad.model.isPaused)
        await pad.model.perform(.remove(phoneID))
        #expect(pad.cards == ["held/" + macID])
        await pad.model.perform(.trust(macID))
        #expect(pad.cards.isEmpty && !pad.model.isPaused)
        #expect(Set(pad.model.status.devices.map(\.name)) == ["Mac", "iPad"])
    }

    @Test func theAppsOwnQuestionsCount() async throws {
        let mac = try await place.first()
        mac.model.appCards = [SyncCard(id: "mine", title: "Two versions", text: "Pick one.")]
        mac.model.appQuestions = 2
        #expect(mac.model.badge == 3)
    }
}

/// The cards for each kind of report, without any engine.
struct CardTests {
    private let now = Date(timeIntervalSince1970: 1_798_000_000)
    private let text = SyncText(app: notes, device: "Mac")

    private func cards(_ change: (inout SyncStatus) -> Void) -> [SyncCard] {
        var status = SyncStatus()
        status.phase = .on
        status.lastSynced = now
        status.deviceNames = ["a": "Old iPhone", "b": "iPad"]
        change(&status)
        return SyncCards(text: text, status: status, now: now).all
    }

    @Test func nothingWrongIsNoCard() { #expect(cards { _ in }.isEmpty) }

    @Test func aHeldDeviceHidesTheDispute() {
        let result = cards {
            $0.report.heldFor = ["a"]
            $0.report.isKeyringDisputed = true
        }
        #expect(result.map(\.title) == ["Is “Old iPhone” still yours?"])
        #expect(result[0].actions.map(\.step) == [.remove("a"), .trust("a")])
        #expect(result[0].actions[0].confirmation != nil)
        #expect(cards { $0.report.isKeyringDisputed = true }.map(\.id) == ["disputed"])
        #expect(cards { $0.trouble = .stalemate }.map(\.id) == ["disputed"])
    }

    @Test func slowThingsWaitBeforeTheyAreACard() {
        var report = SyncReport()
        report.rejected = ["log/x"]
        report.behind = ["b"]
        report.waitingFor = ["a"]
        report.isLeftOut = true
        let first = SyncCards.since([:], after: report, now: now - 4 * 86400)
        #expect(cards { $0.report = report; $0.since = SyncCards.since([:], after: report, now: now) }.isEmpty)
        let kept = SyncCards.since(first, after: report, now: now)
        #expect(kept == first)
        #expect(cards { $0.report = report; $0.since = kept }.map(\.id) == ["leftOut", "waiting/a", "behind", "damaged"])
        #expect(SyncCards.since(first, after: SyncReport(), now: now).isEmpty)
    }

    @Test func aQuietDeviceIsAskedAboutAfterNinetyDays() {
        func card(_ days: Double, kept: Double? = nil) -> [String] {
            cards { status in
                status.devices = [SyncDevice(id: "a", name: "Old iPhone", kind: "iphone", isThisDevice: false, addedAt: now - 400 * 86400, lastSynced: now - days * 86400)]
                status.report.quietDevices = ["a"]
                if let kept { status.quietKept = ["a": now - kept * 86400] }
            }.map(\.id)
        }
        #expect(card(20).isEmpty)
        #expect(card(100) == ["quiet/a"])
        #expect(card(100, kept: 5).isEmpty)
        #expect(card(300, kept: 95) == ["quiet/a"])
    }

    @Test func aSecondLibraryIsJoinedOrAdded() {
        #expect(cards { $0.report.otherVault = OtherVault(vault: "v", wins: true) }.first?.actions.first?.step == .join)
        #expect(cards { $0.report.otherVault = OtherVault(vault: "v", wins: false) }.first?.actions.first?.step == .addDevice)
        #expect(cards { $0.report.otherVault = OtherVault(vault: "v", wins: false); $0.apartFrom = ["v"] }.isEmpty)
    }

    @Test func anotherAccountSaysWhatCantComeAlong() {
        let card = cards { $0.trouble = .accountChanged; $0.filesElsewhere = 38 }.first
        #expect(card?.text.hasSuffix("38 files aren’t on this Mac and can’t come along.") == true)
        #expect(card?.actions.first?.confirmation?.text.contains("38 files") == true)
    }

    @Test func largeThingsAreNamed() {
        guard let id = EntityID.random(kind: "note") else { return }
        #expect(cards { $0.report.tooLarge = [id]; $0.titles = [id: "Diary"] }.first?.text.hasPrefix("“Diary”. Split it") == true)
    }

    @Test func uploadsLeftAreNotUpToDate() {
        var status = SyncStatus()
        status.phase = .on
        status.lastSynced = now - 10
        func headline() -> SyncHeadline { SyncHeadline(status, isSyncing: false, isPaused: false, now: now, text: SyncText(app: notes, device: "Mac")) }
        #expect(headline().title == "Up to date" && headline().detail == "Synced just now")
        status.transfers = SyncTransfers(uploadsLeft: 126, download: SyncProgress(done: 86, total: 212, unit: "songs"))
        #expect(headline().title == "126 files left to upload")
        #expect(headline().kind == .busy)
        status.transferTrouble = .storageFull
        #expect(headline().kind == .waits)
        status.transferTrouble = nil
        status.transfers.uploadsLeft = 0
        #expect(headline().detail == "86 of 212 songs")
        status.transfers.download?.done = 212
        #expect(headline().kind == .good)
    }

    @Test func aTypedCodeIsShownInGroups() {
        #expect(SyncText.codeGroups("abcde") == "ABCD E")
        #expect(SyncText.codeGroups("abcd-efgh jk") == "ABCD EFGH JK")
        #expect(SyncText.codeGroups("ABXCD EF") == "ABXC DEF")
        // The field looks like that already.
        #expect(SyncText.codeGroups("") == nil)
        #expect(SyncText.codeGroups("ABC") == nil)
        #expect(SyncText.codeGroups("abcd ") == nil)
        #expect(SyncText.codeGroups("ABCD EF") == nil)
        #expect(SyncText.codeGroups("j23n-pair:a.b:ABCDE") == nil)
        let code = RecoveryCode()
        #expect(SyncText.codeGroups(code.groups.joined()) == code.text)
    }

    @Test func momentsReadAsInASentence() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_GB"), now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 16)))
        func text(_ before: TimeInterval) -> String { SyncText.moment(now - before, now: now, calendar: calendar, locale: locale) }
        #expect(text(5) == "just now")
        #expect(text(3 * 3600) == "at 13:00")
        #expect(text(20 * 3600) == "yesterday")
        #expect(text(21 * 86400) == "2 December")
        #expect(text(400 * 86400) == "18 November 2025")
    }

    @Test func everyErrorSaysSomething() {
        let errors: [any Error] = [SyncError.wrongCode, SyncError.unreadableCopy, ObjectStoreError.unavailable(CloudKitObjectStore.signedOut), ObjectStoreError.notFound("x"), CloudDataCleared(), CloudAccountChanged()]
        for error in errors { #expect(text.text(for: error).hasSuffix(".")) }
        #expect(SyncText.sentence("") == "Something went wrong. Try again.")
    }

    @Test func anAppWithItsOwnLibrarySaysItsSafe() {
        func said(_ content: String, isPlural: Bool) -> String {
            SyncText(app: SyncAppInfo(name: "People", tagline: "", content: content, isPlural: isPlural, keepsOwnLibrary: true), device: "Mac").openingFailure(SyncError.unreadableCopy)
        }
        let end = "can’t be opened, because its key is missing. That happens when it was moved from another device."
        #expect(said("people and notes", isPlural: true) == "Your people and notes are safe on this Mac, but don’t sync. Sync’s copy of them \(end)")
        #expect(said("library", isPlural: false) == "Your library is safe on this Mac, but doesn’t sync. Sync’s copy of it \(end)")
    }
}
