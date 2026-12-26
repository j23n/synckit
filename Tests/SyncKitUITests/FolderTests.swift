import Foundation
import SyncKit
import Testing
@testable import SyncKitUI

/// Sync through a folder that the person picks, with the steps that the sheets
/// run.
@MainActor
struct FolderTests {
    let place = TestPlace()

    private func folder(_ name: String) throws -> URL {
        let folder = place.folder.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The first device, with sync on in a folder.
    private func first(in folder: URL) async throws -> TestDevice {
        let mac = try place.device("Mac", kind: "mac", mayUseFolder: true)
        try await mac.service.add("From Mac")
        await mac.model.start()
        let flow = FolderFlow(mac.model)
        await flow.choose(folder)
        guard case .check(let checked) = flow.step else { throw Unexpected() }
        #expect(checked.name == "Notes Sync")
        flow.useFolder()
        let code = NewCodeFlow(mac.model, .turnOn, usesFolder: true)
        code.isSaved = true
        await code.use()
        #expect(code.isDone && code.error == nil)
        await mac.model.endTrial()
        return mac
    }

    private func cloudIsEmpty(_ device: TestDevice) async throws -> Bool { try await device.store.list("").isEmpty }

    @Test func turnsOnInAFolder() async throws {
        let music = try folder("Music"), mac = try await first(in: music)
        #expect(mac.model.isOn && mac.model.status.folder?.picked == "Music")
        #expect(FileManager.default.fileExists(atPath: music.appendingPathComponent("Notes Sync/keys").path))
        #expect(try await cloudIsEmpty(mac))
        #expect(mac.model.headline?.detail == "Synced just now, through a folder")
        #expect(mac.model.text.text(for: SyncError.incomplete).hasPrefix("The folder"))
    }

    @Test func leavingTheStepsGoesBackToICloud() async throws {
        let mac = try place.device("Mac", mayUseFolder: true), flow = FolderFlow(mac.model)
        await mac.model.start()
        await flow.choose(try folder("Music"))
        #expect(mac.model.status.folder != nil)
        await mac.model.endTrial()
        #expect(mac.model.status.folder == nil && mac.service.places?.isFolder == false)
        // Or it was stopped then.
        await flow.choose(try folder("Music"))
        await mac.model.start()
        #expect(mac.model.status.folder == nil)
    }

    @Test func theScannedCodeAsksForTheFolder() async throws {
        let music = try folder("Music"), scans = try folder("Scans"), mac = try await first(in: music)
        let phone = try place.device("iPhone", mayUseFolder: true), offer = AddDeviceFlow(mac.model), join = JoinFlow(phone.model)
        await phone.model.start()
        await offer.begin()
        guard case .code(let code)? = offer.step else { throw Unexpected() }
        #expect(await join.use(code.qrContent))
        #expect(join.step == .folder(.init(name: "Music", place: "")))
        await join.choose(scans)
        guard case .noLibrary(let wrong, let expected) = join.step else { throw Unexpected() }
        #expect(wrong.picked == "Scans" && expected?.name == "Music")
        await join.lookAgain()
        guard case .noLibrary = join.step else { throw Unexpected() }
        await join.choose(music)
        try await until { if case .number = join.step { true } else { false } }
        try await until { if case .number? = offer.step { true } else { false } }
        await join.confirm()
        await offer.approve()
        try await until { join.step == .joined && phone.model.status.phase == .on && !phone.model.isSyncing }
        await phone.model.endTrial()
        #expect(try await phone.service.titles() == ["From Mac"])
        #expect(phone.service.places?.isFolder == true && phone.service.places?.isOnTrial == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scans.path).isEmpty)
    }

    @Test func aTypedCodeAsksForThePlace() async throws {
        let phone = try place.device("iPhone", mayUseFolder: true), code = PairingCode(app: "test.notes")
        let plain = JoinFlow(phone.model)
        plain.typed = code.text
        await plain.submit()
        #expect(plain.step == .place)
        await plain.chooseCloud()
        #expect(plain.step == .looking)
        await plain.cancel()
        let told = JoinFlow(phone.model)
        told.typed = code.text
        await told.submit()
        told.chooseFolder()
        #expect(told.step == .folder(nil))
    }

    @Test func anAppWithoutFoldersSaysSo() async throws {
        let phone = try place.device("iPhone"), flow = JoinFlow(phone.model)
        #expect(await flow.use(PairingCode(app: "test.notes", folder: .init(name: "Music", place: "iCloud Drive")).qrContent))
        #expect(flow.step == .code && flow.error?.contains("folder") == true)
    }

    /// The step goes on when the person closes its sheet, and the place must
    /// stay the one that the library is in.
    @Test func closingTheSheetWhileItTurnsOnKeepsTheFolder() async throws {
        let mac = try place.device("Mac", mayUseFolder: true), steps = FolderFlow(mac.model)
        await mac.model.start()
        await steps.choose(try folder("Music"))
        let flow = NewCodeFlow(mac.model, .turnOn, usesFolder: true)
        flow.isSaved = true
        let work = Task { await flow.use() }
        try await until { flow.isWorking || flow.isDone }
        await mac.model.endTrial()
        await work.value
        await mac.model.endTrial()
        #expect(mac.model.isOn && mac.service.places?.isFolder == true && mac.service.places?.isOnTrial == false)
        #expect(try await cloudIsEmpty(mac))
    }

    @Test func aFolderThatIsGoneIsChosenAgain() async throws {
        let music = try folder("Music"), mac = try await first(in: music), moved = place.folder.appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: music, to: moved)
        try await mac.service.add("Milk")
        await mac.model.sync()
        #expect(mac.cards == ["gone"] && mac.model.isPaused)
        #expect(await mac.model.perform(.chooseFolder) == .chooseFolder)
        #expect(await !mac.model.replaceFolder(with: try folder("Other")))
        #expect(mac.model.problem?.contains("Notes Sync") == true && mac.cards == ["gone"])
        #expect(await mac.model.replaceFolder(with: moved))
        #expect(mac.cards.isEmpty && mac.model.headline?.kind == .good)
        #expect(mac.model.status.folder?.picked == "Moved")
    }

    @Test func recoversFromAFolder() async throws {
        let music = try folder("Music"), code = RecoveryCode()
        let mac = try place.device("Mac", mayUseFolder: true)
        try await mac.service.add("From Mac")
        _ = try await mac.model.tryFolder(music)
        let on = NewCodeFlow(mac.model, .turnOn, usesFolder: true, code: code)
        on.isSaved = true
        await on.use()

        let phone = try place.device("iPhone", mayUseFolder: true)
        await phone.model.start()
        let flow = RecoverFlow(phone.model)
        #expect(flow.step == .place)
        await flow.choose(try folder("Scans"))
        guard case .noLibrary = flow.step else { throw Unexpected() }
        await flow.choose(music)
        #expect(flow.step == .code)
        flow.typed = code.text
        await flow.look()
        await flow.chooseDevices()
        if case .question = flow.step { flow.recover(keepingEdits: true) } else if flow.asksAboutRemoving { await flow.askAboutContents() }
        await flow.finished()
        #expect(flow.step == .done)
        #expect(try await phone.service.titles() == ["From Mac"])
        #expect(phone.service.places?.isOnTrial == false && phone.service.places?.isFolder == true)
    }

    @Test func afterTurningOffAnotherPlaceCanBeUsed() async throws {
        let mac = try await first(in: try folder("Music")), off = TurnOffFlow(mac.model)
        await off.begin()
        await off.finished()
        #expect(off.step == .done && mac.model.status.phase == .off)
        #expect(mac.model.foundLibrary == true && mac.model.status.folder != nil)
        let on = NewCodeFlow(mac.model, .turnOn)
        on.isSaved = true
        await on.use()
        #expect(on.isDone && mac.model.isOn && mac.model.status.folder == nil)
        #expect(try await !cloudIsEmpty(mac))
    }

    /// A build that isn't signed for iCloud syncs through folders alone.
    @Test func withoutICloudAFolderIsOffered() async throws {
        let mac = try place.device("Mac", kind: "mac", mayUseFolder: true, hasCloud: false)
        try await mac.service.add("From Mac")
        await mac.model.start()
        #expect(mac.model.offersSync && mac.model.turnOnSheet == .turnOnElsewhere)
        #expect(!mac.model.status.hasStore && mac.cards.isEmpty)
        // There's no list with a folder alone in it.
        let elsewhere = FolderFlow(mac.model)
        #expect(elsewhere.step == .about)
        await elsewhere.choose(try folder("Music"))
        // It has a store now, and still no iCloud.
        #expect(mac.model.status.hasStore && !mac.model.status.hasCloud)
        let on = NewCodeFlow(mac.model, .turnOn, usesFolder: true)
        on.isSaved = true
        await on.use()
        #expect(on.isDone && mac.model.isOn)

        let offer = AddDeviceFlow(mac.model)
        await offer.begin()
        guard case .code(let code)? = offer.step else { throw Unexpected() }
        let phone = try place.device("iPhone", mayUseFolder: true, hasCloud: false), typed = JoinFlow(phone.model)
        await phone.model.start()
        #expect(await typed.use(code.text))
        guard case .folder = typed.step else { throw Unexpected() }
    }

    @Test func aLibraryInICloudIsOutOfReachWithoutIt() async throws {
        let phone = try place.device("iPhone", mayUseFolder: true, hasCloud: false), join = JoinFlow(phone.model)
        await phone.model.start()
        #expect(await join.use(PairingCode(app: "test.notes").qrContent))
        #expect(join.step == .code && join.error?.contains("iCloud") == true)
    }

    /// Only a count that goes down is progress.
    @Test func filesThatDontGoUpAreACardAfterTwoDays() {
        var status = SyncStatus()
        let now = Date(timeIntervalSince1970: 1_798_000_000), text = SyncText(app: notes, device: "iPhone")
        status.phase = .on
        status.folder = SyncFolder(url: URL(fileURLWithPath: "/Music/Notes Sync"), picked: "Music", place: SyncFolder.cloudDrive, tellsUploads: true)
        status.uploads = SyncUploads(files: 126, objects: 300)
        status.uploadsSince = now - 86400
        #expect(SyncCards(text: text, status: status, now: now).all.isEmpty)
        status.uploadsSince = now - 2 * 86400
        let card = SyncCards(text: text, status: status, now: now).all.first
        #expect(card?.id == "stuck" && card?.title == "iCloud Drive isn’t uploading")
        #expect(card?.text.hasPrefix("126 files have waited for 2 days.") == true)
        #expect(card?.actions.map(\.title) == ["Open Settings", "Not Now"])
        let headline = SyncHeadline(status, isSyncing: false, isPaused: false, now: now, text: text)
        #expect(headline.title == "126 files left to upload" && headline.detail == "iCloud Drive uploads them, also when Notes is closed.")
    }
}
