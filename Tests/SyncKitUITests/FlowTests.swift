import Foundation
import SyncKit
import Testing
@testable import SyncKitUI

/// The steps as the sheets run them, with real engines and one folder.
@MainActor
struct FlowTests {
    let place = TestPlace()

    // MARK: Turning on

    @Test func turnsOnOnlyOnceTheCodeIsSaved() async throws {
        let phone = try place.device("iPhone")
        try await phone.service.add("Milk")
        await phone.model.start()
        #expect(phone.model.offersSync)
        let flow = NewCodeFlow(phone.model, .turnOn)
        await flow.use()
        #expect(!flow.isDone && !phone.model.isOn)
        flow.isSaved = true
        await flow.use()
        #expect(flow.isDone && phone.model.isOn)
        #expect(!phone.model.offersSync)
        #expect(phone.model.headline?.title == "Up to date")
    }

    @Test func aSecondLibraryIsAskedAboutAndStaysApart() async throws {
        _ = try await place.first()
        let phone = try place.device("iPhone")
        try await phone.service.add("Milk")
        await phone.model.start()
        #expect(phone.model.foundLibrary == true)
        #expect(phone.cards == ["found"])
        let flow = NewCodeFlow(phone.model, .turnOn)
        flow.isSaved = true
        await flow.use()
        #expect(flow.foundLibrary && !flow.isDone && flow.error == nil)
        await flow.use(besidesOthers: true)
        #expect(flow.isDone && phone.model.isOn)
        // SyncKit reports the other one for a day.
        #expect(phone.model.status.report.otherVault != nil)
        #expect(phone.cards.isEmpty)
    }

    /// The first sync of a large library takes minutes.
    @Test func theStepsEndBeforeTheFirstSync() async throws {
        let phone = try place.device("iPhone")
        let milk = try await phone.service.add("Milk")
        await phone.model.start()
        phone.store.held = "log/"
        let flow = NewCodeFlow(phone.model, .turnOn)
        flow.isSaved = true
        let using = Task { await flow.use() }
        try await until { flow.isDone && phone.model.isOn && phone.model.isSyncing }
        #expect(phone.model.isFirstSync)
        #expect(phone.model.headline?.title == "Syncing for the first time" && phone.model.headline?.kind == .busy)
        // The person goes on meanwhile.
        try await phone.service.rename(milk, "Oat milk")
        #expect(try await phone.service.titles() == ["Oat milk"])
        phone.store.held = nil
        await using.value
        #expect(!phone.model.isFirstSync && phone.model.headline?.title == "Up to date")
        await phone.model.sync()
        #expect(try await !phone.service.engine.hasUnsentEdits())
    }

    @Test func staysOnWhenTheFirstSyncFails() async throws {
        let phone = try place.device("iPhone")
        phone.store.fail(ObjectStoreError.unavailable("No connection"))
        await phone.model.start()
        #expect(phone.model.foundLibrary == nil)
        let flow = NewCodeFlow(phone.model, .turnOn)
        flow.isSaved = true
        await flow.use()
        // Without a connection, nobody knows whether there is a library.
        #expect(!flow.isDone && flow.error == "No connection.")
        phone.store.fail(nil)
        await flow.use()
        #expect(flow.isDone)
    }

    // MARK: Adding a device

    @Test(arguments: [true, false])
    func joinsAndKeepsWhatIsHereOnlyWhenAsked(keeps: Bool) async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        try await phone.service.add("Milk")
        try await place.pair(phone, via: mac, keepingEdits: keeps)
        #expect(try await phone.service.titles() == (keeps ? ["From Mac", "Milk"] : ["From Mac"]))
        #expect(phone.service.reloads == 1)
        #expect(mac.model.status.devices.map(\.name) == ["Mac", "iPhone"])
        #expect(phone.model.status.devices.first?.isThisDevice == true)
    }

    @Test func asksAboutWhatIsHereOnlyWhenThereIsSomething() async throws {
        let phone = try place.device("iPhone"), code = PairingCode(app: "test.notes")
        let flow = JoinFlow(phone.model)
        flow.typed = "ABCD"
        #expect(!flow.canContinue)
        flow.typed = PairingCode(app: "other").qrContent
        await flow.submit()
        #expect(flow.step == .code && flow.error != nil)
        try await phone.service.add("Milk")
        flow.typed = code.text.lowercased()
        await flow.submit()
        #expect(flow.step == .question(.addOrRemove(SyncContents("1 notes"))))
        let empty = try place.device("iPad", kind: "ipad"), other = JoinFlow(empty.model)
        #expect(await other.use(code.qrContent))
        #expect(other.step == .looking)
        await other.cancel()
    }

    @Test func aMistypedCodeIsRefusedOnce() async throws {
        let phone = try place.device("iPhone"), flow = JoinFlow(phone.model)
        flow.typed = "ABCD EFGH JKLM NPQR STUV"
        await flow.submit()
        #expect(flow.step == .code && flow.error?.contains("typing mistake") == true)
        flow.error = nil
        flow.typed = "ABCD EFGH JKLM NPQR STUW"
        await flow.submit()
        #expect(flow.step == .code && flow.error != nil)
        flow.error = nil
        flow.typed = PairingCode(app: "test.notes").text
        await flow.submit()
        #expect(flow.step == .looking && flow.error == nil)
        await flow.cancel()
    }

    /// Earlier versions show codes without check characters.
    @Test func aCodeWithoutCheckCharactersWorksTheSecondTime() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone"), flow = JoinFlow(phone.model)
        let code = try #require(PairingCode("ABCD EFGH JKLM NPQR STUV", app: "test.notes")), offered = place.clock.now
        flow.typed = code.text
        await flow.submit()
        #expect(flow.step == .code)
        await flow.submit()
        #expect(flow.step == .looking)
        for _ in 0..<500 {
            if case .number = flow.step { break }
            _ = try await mac.service.joinRequest(for: code, offeredAt: offered)
            try await Task.sleep(for: .milliseconds(10))
        }
        if case .number = flow.step {} else { Issue.record("The other device wasn’t found") }
        await flow.cancel()
    }

    /// Lets the time pass after which the person is asked to check the code.
    private func waitInVain(_ join: JoinFlow, _ device: TestDevice) async throws {
        for _ in 0..<500 where try await device.store.list("pair/").isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(join.step == .looking)
        place.clock.advance(days: (JoinFlow.patience + 1) / 86400)
        try await until { join.step != .looking }
    }

    @Test func asksToCheckTheCodeWhenNothingComes() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        let offer = AddDeviceFlow(mac.model), join = JoinFlow(phone.model)
        await offer.begin()
        guard case .code(let code)? = offer.step else { throw Unexpected() }
        let wrong = PairingCode(app: "test.notes")
        await join.use(wrong.text)
        try await waitInVain(join, phone)
        #expect(join.step == .stillLooking(wrong.groups))
        join.enterAgain()
        #expect(join.step == .code)
        #expect(await join.use(code.text))
        try await until { if case .number = join.step { true } else { false } }
        #expect(join.error == nil)
        await join.cancel()
        await offer.cancel()
    }

    @Test func theSameCodeGoesOnWhenItIsEnteredAgain() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone"), code = PairingCode(app: "test.notes"), join = JoinFlow(phone.model)
        await join.use(code.text)
        try await waitInVain(join, phone)
        #expect(join.step == .stillLooking(code.groups))
        // The other device has seen the commitment by now, and takes no other.
        #expect(try await mac.service.joinRequest(for: code, offeredAt: place.clock.now) == nil)
        join.enterAgain()
        #expect(await join.use(code.text))
        try await until { if case .number = join.step { true } else { false } }
        #expect(try await mac.service.joinRequest(for: code, offeredAt: place.clock.now) != nil)
        await join.cancel()
    }

    @Test func differentNumbersAddNothing() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        try await phone.service.add("Milk")
        let offer = AddDeviceFlow(mac.model), join = JoinFlow(phone.model)
        await offer.begin()
        guard case .code(let code)? = offer.step else { throw Unexpected() }
        await join.use(code.text)
        join.begin(keepingEdits: false)
        try await until { if case .number = join.step { true } else { false } }
        await join.isDifferent()
        #expect(join.step == .different)
        await offer.cancel()
        #expect(await phone.service.phase == .off)
        #expect(try await phone.service.titles() == ["Milk"])
        #expect(await mac.service.devices().count == 1)
        join.restart()
        #expect(join.step == .code)
    }

    @Test func theNewDeviceHearsThatItWasNotAdded() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        let offer = AddDeviceFlow(mac.model), join = JoinFlow(phone.model)
        await offer.begin()
        guard case .code(let code)? = offer.step else { throw Unexpected() }
        await join.use(code.text)
        try await until { if case .number = join.step { true } else { false } }
        try await until { if case .number = offer.step { true } else { false } }
        await join.confirm()
        // "It's Different" there shows a new code.
        await offer.begin()
        try await until { join.step == .refused }
        #expect(join.error == nil)
        #expect(await phone.service.phase == .off)
        #expect(await mac.service.devices().count == 1)
        join.restart()
        #expect(join.step == .code)
        await offer.cancel()
    }

    @Test func theOwnerHasToConfirmANewDevice() async throws {
        let code = RecoveryCode(), mac = try place.device("Mac", kind: "mac", confirms: false), phone = try place.device("iPhone")
        try await mac.service.start(savedCode: code, besidesOthers: false)
        let offer = AddDeviceFlow(mac.model), join = JoinFlow(phone.model)
        await offer.begin()
        guard case .code(let pairing)? = offer.step else { throw Unexpected() }
        await join.use(pairing.text)
        try await until { if case .number = offer.step { true } else { false } }
        await offer.approve()
        #expect(await mac.service.devices().count == 1)
        if case .number = offer.step {} else { Issue.record("It should ask again") }
        await join.cancel()
        await offer.cancel()
    }

    @Test func aCodeExpiresAndANewOneReplacesIt() async throws {
        let mac = try await place.first(), offer = AddDeviceFlow(mac.model)
        await offer.begin()
        let first = offer.step
        place.clock.advance(days: 1)
        try await until { offer.step == .expired }
        await offer.begin()
        if case .code? = offer.step {} else { Issue.record("No new code") }
        #expect(offer.step != first)
        await offer.cancel()
    }

    // MARK: Recovering

    @Test func recoversWithTheDevicesThatArePicked() async throws {
        let code = RecoveryCode(), mac = try await place.first(code: code), pad = try place.device("iPad", kind: "ipad")
        try await place.pair(pad, via: mac)
        let phone = try place.device("iPhone"), flow = RecoverFlow(phone.model)
        flow.typed = RecoveryCode().text
        await flow.look()
        #expect(flow.step == .code && flow.error != nil)
        flow.error = nil
        flow.typed = code.text
        await flow.look()
        #expect(flow.step == .devices)
        #expect(Set(flow.candidates.map(\.name)) == ["Mac", "iPad"])
        flow.keeping = Set(flow.candidates.filter { $0.name == "Mac" }.map(\.id))
        #expect(flow.removed.map(\.name) == ["iPad"])
        await flow.chooseDevices()
        #expect(flow.asksAboutRemoving && flow.step == .devices)
        await flow.askAboutContents()
        await flow.finished()
        #expect(flow.step == .done && flow.error == nil)
        #expect(Set(phone.model.status.devices.map(\.name)) == ["iPhone", "Mac"])
        #expect(try await phone.service.titles() == ["From Mac"])
        await pad.model.sync()
        #expect(pad.cards == ["removed"])
        #expect(pad.model.isPaused)
    }

    @Test func recoveringRemovesNoDeviceWithoutAsking() async throws {
        let code = RecoveryCode(), mac = try await place.first(code: code)
        let phone = try place.device("iPhone"), flow = RecoverFlow(phone.model)
        flow.typed = code.text
        await flow.look()
        #expect(flow.keeping.isEmpty)
        await flow.chooseDevices()
        #expect(flow.asksAboutRemoving && flow.step == .devices)
        #expect(await phone.service.phase == .off)
        flow.asksAboutRemoving = false
        flow.keeping = Set(flow.candidates.map(\.id))
        await flow.chooseDevices()
        await flow.finished()
        #expect(!flow.asksAboutRemoving && flow.step == .done)
        await mac.model.sync()
        #expect(mac.cards.isEmpty)
        #expect(mac.model.status.devices.count == 2)
    }

    @Test func recoverSaysWhenThereIsNothing() async throws {
        let phone = try place.device("iPhone"), flow = RecoverFlow(phone.model)
        flow.typed = "K7QM"
        await flow.look()
        #expect(flow.error?.contains("whole recovery code") == true)
        flow.error = nil
        flow.typed = RecoveryCode().text
        await flow.look()
        #expect(flow.step == .code && flow.error != nil)
    }

    // MARK: The recovery code

    @Test func changesTheCode() async throws {
        let old = RecoveryCode(), mac = try await place.first(code: old)
        let wrong = NewCodeFlow(mac.model, .change(from: RecoveryCode()))
        wrong.isSaved = true
        await wrong.use()
        #expect(wrong.isCurrentWrong && !wrong.isDone)
        let flow = NewCodeFlow(mac.model, .change(from: old))
        flow.isSaved = true
        await flow.use()
        #expect(flow.isDone)
        #expect(try await mac.service.keyringSides(with: flow.code).count == 1)
        #expect(mac.cards.isEmpty)
    }

    @Test func anotherDeviceLearnsThatTheCodeChanged() async throws {
        let old = RecoveryCode(), mac = try await place.first(code: old), phone = try place.device("iPhone")
        try await place.pair(phone, via: mac)
        let flow = NewCodeFlow(mac.model, .change(from: old))
        flow.isSaved = true
        await flow.use()
        await phone.model.sync()
        #expect(phone.cards == ["code"])
        // It stays until the person has read it.
        await phone.model.sync()
        #expect(phone.cards == ["code"])
        await phone.model.perform(.acknowledgeCode)
        #expect(phone.cards.isEmpty)
    }

    @Test func setsSyncUpAgainWithoutTheCode() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        try await place.pair(phone, via: mac)
        let flow = NewCodeFlow(mac.model, .startOver)
        flow.isSaved = true
        await flow.use()
        #expect(flow.isDone && flow.error == nil)
        #expect(mac.model.status.devices.map(\.name) == ["Mac"])
        #expect(try await mac.service.titles() == ["From Mac"])
        try await phone.service.add("Unsent")
        await phone.model.sync()
        #expect(phone.cards == ["removed"])
        // It was in the library before, so what it hasn't sent goes along.
        #expect(await phone.service.joinQuestion() == .none)
        try await place.pair(phone, via: mac)
        await mac.model.sync()
        #expect(try await mac.service.titles() == ["From Mac", "Unsent"])
    }
}
