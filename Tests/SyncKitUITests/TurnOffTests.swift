import Foundation
import SyncKit
import Testing
@testable import SyncKitUI

@MainActor
struct TurnOffTests {
    let place = TestPlace()

    @Test func itKeepsTheLibraryAndStopsAsking() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        try await place.pair(phone, via: mac)
        try await phone.service.add("From iPhone")
        let flow = TurnOffFlow(phone.model)
        #expect(!flow.isAlone)
        await flow.begin()
        #expect(flow.step == .done && flow.error == nil)
        #expect(phone.model.status.phase == .off && !phone.model.isOn)
        #expect(phone.model.status.turnedOff == .shared)
        #expect(phone.model.foundLibrary == true)
        #expect(phone.model.headline == nil)
        #expect(phone.cards.isEmpty && !phone.model.offersSync)
        #expect(try await phone.service.titles() == ["From Mac", "From iPhone"])
        #expect(phone.service.failures.isEmpty)
        // The last changes went out first.
        await mac.model.sync()
        #expect(try await mac.service.titles() == ["From Mac", "From iPhone"])
        // It comes back with what changed meanwhile.
        try await phone.service.add("While off")
        try await place.pair(phone, via: mac)
        #expect(phone.model.status.turnedOff == nil)
        await phone.model.sync()
        await mac.model.sync()
        #expect(try await mac.service.titles() == ["From Mac", "From iPhone", "While off"])
    }

    @Test func theOnlyDeviceComesBackWithTheCode() async throws {
        let code = RecoveryCode()
        let mac = try await place.first(code: code)
        let flow = TurnOffFlow(mac.model)
        #expect(flow.isAlone)
        await flow.begin()
        #expect(mac.model.status.turnedOff == .alone)
        let recover = RecoverFlow(mac.model)
        recover.typed = code.text
        await recover.look()
        #expect(recover.error == nil)
        recover.recover(keepingEdits: true)
        await recover.finished()
        #expect(recover.step == .done)
        #expect(mac.model.isOn && mac.model.status.turnedOff == nil)
        #expect(try await mac.service.titles() == ["From Mac"])
    }

    @Test func itWorksOffline() async throws {
        let mac = try await place.first()
        try await mac.service.add("Unsent")
        mac.store.fail(ObjectStoreError.unavailable("No connection"))
        let flow = TurnOffFlow(mac.model)
        await flow.begin()
        #expect(flow.step == .done && flow.error == nil)
        #expect(try await mac.service.titles() == ["From Mac", "Unsent"])
        #expect(mac.model.foundLibrary == nil && mac.cards.isEmpty && !mac.model.offersSync)
    }

    @Test func filesComeFirst() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        let blob = try await mac.service.engine.attach(Data(repeating: 7, count: 400), to: try await mac.service.add("Photo"), as: "file")
        await mac.model.syncWithFiles()
        try await place.pair(phone, via: mac)
        #expect(await phone.service.filesElsewhere() == 1)
        let flow = TurnOffFlow(phone.model)
        await flow.begin()
        await flow.finished()
        #expect(flow.step == .done)
        #expect(try await phone.service.engine.read(blob) == Data(repeating: 7, count: 400))
    }

    @Test func missingFilesAreAQuestion() async throws {
        let mac = try await place.first(), phone = try place.device("iPhone")
        try await mac.service.engine.attach(Data(repeating: 7, count: 400), to: try await mac.service.add("Photo"), as: "file")
        await mac.model.syncWithFiles()
        try await place.pair(phone, via: mac)
        phone.store.fail(ObjectStoreError.unavailable("No connection"))
        let flow = TurnOffFlow(phone.model)
        await flow.begin()
        await flow.finished()
        #expect(flow.step == .missing && flow.filesLeft == 1)
        #expect(flow.error == "No connection.")
        #expect(phone.model.isOn)
        await flow.turnOffAnyway()
        #expect(flow.step == .done && !phone.model.isOn)
        // Back in the library, the file can come.
        phone.store.fail(nil)
        try await place.pair(phone, via: mac)
        try await phone.service.fetchEverything()
        #expect(await phone.service.filesElsewhere() == 0)
    }

    @Test func onlyTheOwnerCanTurnItOff() async throws {
        let mac = try place.device("Mac", kind: "mac", confirms: false)
        try await mac.service.start(savedCode: RecoveryCode(), besidesOthers: false)
        await mac.model.start()
        let flow = TurnOffFlow(mac.model)
        await flow.begin()
        #expect(flow.step == .question && !flow.isWorking && mac.model.isOn)
    }
}
