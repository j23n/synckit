import Foundation
import Testing
@testable import SyncKit
@testable import SyncKitUI

/// Sync through a storage service, with the steps that the sheets run.
@MainActor
struct ServiceFlowTests {
    let place = TestPlace(), google = FakeGoogle(), cloud = FakeNextcloud()

    private func mac(_ web: FakeService) async throws -> TestDevice {
        let mac = try place.device("Mac", kind: "mac", web: web)
        try await mac.service.add("From Mac")
        await mac.model.start()
        return mac
    }

    /// Turns on sync once the account is chosen.
    private func turnOn(_ device: TestDevice, code: RecoveryCode = RecoveryCode()) async throws {
        let flow = NewCodeFlow(device.model, .turnOn, usesOther: true, code: code)
        flow.isSaved = true
        await flow.use()
        #expect(flow.isDone && flow.error == nil)
        await device.model.endTrial()
    }

    private func firstInGoogle(code: RecoveryCode = RecoveryCode()) async throws -> TestDevice {
        let mac = try await mac(google), flow = FolderFlow(mac.model)
        flow.choose(.googleDrive)
        await flow.signIn(on: FakePage.signsIn(as: "anna"))
        guard case .account(let account) = flow.step else { throw Unexpected() }
        #expect(account.name == "anna@example.org")
        flow.useAccount()
        #expect(flow.step == .code)
        try await turnOn(mac, code: code)
        return mac
    }

    private func firstInNextcloud() async throws -> TestDevice {
        let mac = try await mac(cloud), flow = FolderFlow(mac.model)
        flow.choose(.nextcloud)
        await flow.signIn(server: "cloud.example.org", on: FakePage.signsIn(as: "anna", to: cloud))
        guard case .account = flow.step else { throw Unexpected() }
        try await turnOn(mac)
        return mac
    }

    @Test func turnsOnInAnAccount() async throws {
        google.room = 5_000_000
        let mac = try await firstInGoogle()
        #expect(mac.model.isOn && mac.model.status.service?.kind == .googleDrive && mac.model.status.folder == nil)
        #expect(try await mac.store.list("").isEmpty)
        #expect(mac.model.headline?.detail == "Synced just now, through Google Drive")
        #expect(mac.model.text.text(for: SyncError.incomplete).hasPrefix("Google Drive"))
        #expect(mac.service.places?.isOnTrial == false)
        // Another device is told that there's a library.
        let phone = try place.device("iPhone", web: google), flow = FolderFlow(phone.model)
        await phone.model.start()
        flow.choose(.googleDrive)
        await flow.signIn(on: FakePage.signsIn(as: "anna"))
        guard case .libraryIn = flow.step else { throw Unexpected() }
        await flow.signIn(on: FakePage.signsIn(as: "max"))
        guard case .account(let other) = flow.step else { throw Unexpected() }
        #expect(other.name == "max@example.org" && flow.roomLeft != nil)
    }

    @Test func leavingThePageChangesNothing() async throws {
        let mac = try await mac(google), flow = FolderFlow(mac.model)
        flow.choose(.googleDrive)
        await flow.signIn(on: FakePage { _ in throw CancellationError() })
        #expect(flow.step == .signIn(.googleDrive) && flow.error == nil && !flow.isWorking)
        await flow.signIn(on: FakePage { _ in throw SignInError.refused(.googleDrive) })
        #expect(flow.step == .signIn(.googleDrive) && flow.error == "Notes can’t sync through Google Drive without your permission.")
        #expect(mac.model.status.service == nil && mac.service.places?.isOnTrial == false)
        flow.choosePlace()
        #expect(flow.step == .place)
    }

    /// The step was closed, and its page with it.
    @Test func closingTheStepClosesThePage() async throws {
        let mac = try await mac(google), flow = FolderFlow(mac.model)
        flow.choose(.googleDrive)
        mac.model.runSignIn { await flow.signIn(on: FakePage { url in
            // It comes back all the same.
            try? await Task.sleep(for: .seconds(60))
            return try await FakePage.signsIn(as: "anna").answer(url)
        }) }
        try await until { flow.isWorking }
        mac.model.cancelSignIn()
        await mac.model.endTrial()
        try await until { !flow.isWorking }
        #expect(mac.model.status.service == nil && mac.service.places?.isOnTrial == false && flow.error == nil)
    }

    @Test func theScannedCodeAsksForTheAccount() async throws {
        let mac = try await firstInGoogle(), phone = try place.device("iPhone", web: google)
        let offer = AddDeviceFlow(mac.model), join = JoinFlow(phone.model)
        await phone.model.start()
        await offer.begin()
        guard case .code(let code)? = offer.step else { throw Unexpected() }
        #expect(await join.use(code.qrContent))
        #expect(join.step == .signIn(.googleDrive, "anna@example.org"))
        await join.signIn(on: FakePage.signsIn(as: "max"))
        guard case .noLibraryIn(let wrong, let expected) = join.step else { throw Unexpected() }
        #expect(wrong.name == "max@example.org" && expected == "anna@example.org")
        await join.lookAgain()
        guard case .noLibraryIn = join.step else { throw Unexpected() }
        await join.signIn(on: FakePage.signsIn(as: "anna"))
        try await until { if case .number = join.step { true } else { false } }
        try await until { if case .number? = offer.step { true } else { false } }
        await join.confirm()
        await offer.approve()
        try await until { join.step == .joined && phone.model.status.phase == .on && !phone.model.isSyncing }
        await phone.model.endTrial()
        #expect(try await phone.service.titles() == ["From Mac"])
        #expect(phone.service.places?.account?.name == "anna@example.org" && phone.service.places?.isOnTrial == false)

        // A device that syncs elsewhere has to stop first.
        let ipad = JoinFlow(phone.model)
        await ipad.use(PairingCode(app: "test.notes", service: .init(kind: .googleDrive, account: "max@example.org")).qrContent)
        #expect(ipad.error?.contains("another Google Drive account") == true)
    }

    @Test func aTypedCodeAsksForThePlace() async throws {
        let phone = try place.device("iPhone", hasCloud: false, web: google), join = JoinFlow(phone.model)
        await phone.model.start()
        #expect(FolderFlow(phone.model).step == .place)
        #expect(await join.use(PairingCode(app: "test.notes").text))
        #expect(join.step == .place)
        join.choose(.oneDrive)
        #expect(join.step == .signIn(.oneDrive, nil))
        join.choosePlace()
        #expect(join.step == .place)
    }

    @Test func anAppWithoutTheServiceSaysSo() async throws {
        let phone = try place.device("iPhone", mayUseFolder: true), join = JoinFlow(phone.model)
        #expect(await join.use(PairingCode(app: "test.notes", service: .init(kind: .oneDrive, account: "a@example.org")).qrContent))
        #expect(join.step == .code && join.error?.contains("OneDrive") == true)
    }

    @Test func recoversFromAnAccount() async throws {
        let code = RecoveryCode()
        _ = try await firstInGoogle(code: code)
        let phone = try place.device("iPhone", web: google)
        await phone.model.start()
        let flow = RecoverFlow(phone.model)
        #expect(flow.step == .place)
        flow.choose(.googleDrive)
        await flow.signIn(on: FakePage.signsIn(as: "max"))
        guard case .noLibraryIn = flow.step else { throw Unexpected() }
        await flow.signIn(on: FakePage.signsIn(as: "anna"))
        #expect(flow.step == .code)
        flow.typed = code.text
        await flow.look()
        await flow.chooseDevices()
        if case .question = flow.step { flow.recover(keepingEdits: true) } else if flow.asksAboutRemoving { await flow.askAboutContents() }
        await flow.finished()
        #expect(flow.step == .done)
        #expect(try await phone.service.titles() == ["From Mac"])
        #expect(phone.service.places?.serviceKind == .googleDrive && phone.service.places?.isOnTrial == false)
    }

    @Test func anEndedSignInIsACard() async throws {
        let mac = try await firstInNextcloud()
        cloud.endAccess()
        try await mac.service.add("Milk")
        await mac.model.sync()
        #expect(mac.cards == ["signIn"] && mac.model.isPaused)
        #expect(await mac.model.perform(.signIn) == .signIn)
        // Another account doesn't have the library.
        #expect(await !mac.model.signInAgain(server: "cloud.example.org", on: FakePage.signsIn(as: "max", to: cloud)))
        #expect(mac.model.problem?.contains("anna@cloud.example.org") == true && mac.cards == ["signIn"])
        mac.model.problem = nil
        #expect(await !mac.model.signInAgain(server: "cloud.example.org", on: FakePage { _ in throw CancellationError() }))
        #expect(mac.model.problem == nil)
        #expect(await mac.model.signInAgain(server: "cloud.example.org", on: FakePage.signsIn(as: "anna", to: cloud)))
        #expect(mac.cards.isEmpty && mac.model.headline?.kind == .good)
    }

    @Test func aFolderThatIsGoneIsUploadedAgain() async throws {
        let mac = try await firstInNextcloud()
        cloud.removeFolder()
        await mac.model.sync()
        #expect(mac.model.cards.first?.title == "Your library is gone from Nextcloud")
        #expect(await mac.model.perform(.startAgain) == nil)
        #expect(mac.cards.isEmpty && mac.service.startedAgain == 1)
        #expect(!cloud.paths.isEmpty)
    }

    /// It says since when, once it's a day.
    @Test func aServerThatDoesNotAnswerIsACardAfterADay() async throws {
        let mac = try await firstInNextcloud()
        func fail() async {
            cloud.once { _ in throw URLError(.cannotConnectToHost) }
            await mac.model.sync()
        }
        await fail()
        #expect(mac.cards.isEmpty && mac.model.status.trouble == .waits("cloud.example.org can’t be reached."))
        place.clock.advance(days: 1.5)
        await fail()
        #expect(mac.cards == ["unreachable"])
        await mac.model.sync()
        #expect(mac.cards.isEmpty && mac.model.status.since.isEmpty)
    }

    @Test func turningOffAndOnInICloud() async throws {
        let mac = try await firstInGoogle(), off = TurnOffFlow(mac.model)
        await off.begin()
        await off.finished()
        #expect(off.step == .done && mac.model.status.phase == .off && mac.model.foundLibrary == true)
        #expect(RecoverFlow(mac.model).step == .code)
        let on = NewCodeFlow(mac.model, .turnOn)
        on.isSaved = true
        await on.use()
        #expect(on.isDone && mac.model.isOn && mac.model.status.service == nil)
        #expect(try await !mac.store.list("").isEmpty)
    }

    @Test func aFullAccountIsACard() {
        var status = SyncStatus()
        status.phase = .on
        status.service = ServiceAccount(kind: .googleDrive, id: "a", name: "anna@example.org")
        status.transferTrouble = .storageFull
        status.transfers = SyncTransfers(uploadsLeft: 126)
        let text = SyncText(app: notes, device: "iPhone", service: status.service)
        func card() -> SyncCard? { SyncCards(text: text, status: status, now: Date()).all.first }
        #expect(card()?.title == "Your Google Drive is full" && card()?.actions.map(\.title) == ["Manage Storage", "Try Again"])
        status.service = ServiceAccount(kind: .nextcloud, id: "a", name: "anna@cloud.example.org")
        #expect(card()?.actions.map(\.title) == ["Try Again"])
        #expect(SyncTrouble(ObjectStoreError.unavailable(ServiceObjectStore.storageFull), text) == .storageFull)
        #expect(SyncText.server("anna@mail.example@cloud.example.org/files") == "cloud.example.org/files")
    }
}
