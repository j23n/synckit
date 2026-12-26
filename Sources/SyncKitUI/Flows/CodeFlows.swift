import Foundation
import Observation
import SyncKit

/// Shows a new recovery code once, then makes it count: to turn on sync, to
/// replace the code, or to set sync up again without the old one.
@Observable
@MainActor
final class NewCodeFlow {
    enum Purpose: Equatable {
        case turnOn
        case change(from: RecoveryCode)
        case startOver
    }

    let purpose: Purpose
    /// Whether sync is turned on in the place on trial, which is a folder or an
    /// account, and not in iCloud.
    let usesOther: Bool
    let code: RecoveryCode
    var isSaved = false
    var error: String?
    /// The place has a library already. Ask whether to join it or to set up
    /// another one, with `use(besidesOthers: true)`.
    var foundLibrary = false
    private(set) var isWorking = false
    private(set) var isDone = false
    /// The current code turned out wrong, so the person has to type it again.
    private(set) var isCurrentWrong = false

    @ObservationIgnored private let model: SyncModel

    init(_ model: SyncModel, _ purpose: Purpose, usesOther: Bool = false, code: RecoveryCode = RecoveryCode()) {
        (self.model, self.purpose, self.usesOther, self.code) = (model, purpose, usesOther, code)
    }

    var canUse: Bool { isSaved && !isWorking && !isDone }

    func use(besidesOthers: Bool = false) async {
        guard canUse, let service = model.service else { return }
        isWorking = true
        defer { isWorking = false }
        if purpose == .turnOn, !usesOther { await model.tryCloud() }
        await model.holdingPlace { await use(service, besidesOthers) }
    }

    private func use(_ service: any SyncService, _ besidesOthers: Bool) async {
        do {
            switch purpose {
            case .turnOn: try await turnOn(service, besidesOthers)
            case .change(let current):
                guard await model.confirmsOwner("Change your recovery code") else { return }
                try await service.changeRecoveryCode(from: current, to: code)
                try? await service.acknowledgeCodeChange()
            case .startOver:
                guard await model.confirmsOwner("Set up sync again") else { return }
                try await startOver(service)
            }
        } catch SyncError.alreadySetUp where purpose == .turnOn {
            foundLibrary = true
            return
        } catch SyncError.wrongCode {
            isCurrentWrong = true
            self.error = model.text.text(for: SyncError.wrongCode)
            return
        } catch {
            self.error = model.text.text(for: error)
            // The new code may count already. The same two settle it.
            if case .change = purpose { self.error = model.text.text(for: error) + " The new code may count already. Keep both codes, and try again here." }
            return
        }
        isDone = true
        await model.changedVault(joined: false)
    }

    private func turnOn(_ service: any SyncService, _ besidesOthers: Bool) async throws {
        if usesOther, let places = await service.places {
            // Another device may have begun there meanwhile.
            if !besidesOthers, try await service.vaultExists() { throw SyncError.alreadySetUp }
            try places.makeFolder()
        }
        do { try await service.start(savedCode: code, besidesOthers: besidesOthers) } catch {
            // When only the first sync failed, sync is on, and goes on later.
            guard await service.phase == .on else { throw error }
        }
        if besidesOthers { model.keepApart(from: nil) }
    }

    private func startOver(_ service: any SyncService) async throws {
        let old = await service.devices().first(where: \.isThisDevice)?.id
        do { try await service.startOver(savedCode: code) } catch {
            // As above. In a new library, this device has a new ID.
            guard await service.devices().first(where: \.isThisDevice)?.id != old else { throw error }
        }
    }
}

/// Opens the library with the recovery code: when the other devices are lost,
/// or when they removed each other.
@Observable
@MainActor
final class RecoverFlow {
    enum Step: Equatable {
        /// Where the library is.
        case place
        /// The folder that the person picked has no library.
        case noLibrary(SyncFolder)
        /// The person has to sign in to the service that has it.
        case signIn(ServiceKind)
        /// The account that they signed in to has no library.
        case noLibraryIn(ServiceAccount)
        case code
        /// Devices removed each other. The person picks the list that has
        /// their devices.
        case sides
        case devices
        case question(SyncJoinQuestion)
        case working
        case done
    }

    var typed = ""
    var error: String?
    /// The devices that the person still has. The others are removed.
    var keeping: Set<String> = []
    /// Some devices aren't among those to keep. Ask whether to remove
    /// ``removed``, with `askAboutContents()`.
    var asksAboutRemoving = false
    /// Some of what the devices wrote is missing. Ask whether to go on without
    /// it, with `recover(acceptingLosses: true)`.
    var isIncomplete = false
    private(set) var step: Step
    private(set) var isLooking = false
    private(set) var sides: [KeyringSide] = []
    private(set) var side: KeyringSide?

    @ObservationIgnored private let model: SyncModel
    @ObservationIgnored private var keepingEdits = true
    /// Whether to name the side even if there's only one, because the list of
    /// devices isn't complete.
    @ObservationIgnored private var namesSide = false
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ model: SyncModel) {
        self.model = model
        let status = model.status
        // A device that turned sync off in another place is already there.
        let isThere = (status.folder != nil || status.service != nil) && status.vaultExists == true
        step = status.mayUseFolder && status.phase == .off && !isThere ? .place : .code
    }

    /// For previews and pictures.
    init(_ model: SyncModel, sides: [KeyringSide] = [], step: Step) {
        (self.model, self.sides, self.step, side) = (model, sides, step, sides.first)
    }

    // MARK: Where the library is

    func chooseCloud() async {
        guard step == .place else { return }
        await model.tryCloud()
        step = .code
    }

    func choose(_ folder: URL) async {
        guard !isLooking else { return }
        do {
            guard let folder = try await model.tryFolder(folder) else { return }
            await look(or: .noLibrary(folder))
        } catch { self.error = model.text.text(for: error) }
    }

    func choose(_ kind: ServiceKind) { if step == .place { step = .signIn(kind) } }

    /// Back to the list of places.
    func choosePlace() { if case .signIn = step, !isLooking { step = .place } }

    /// - Parameter server: the address that the person typed, for Nextcloud.
    func signIn(server: String = "", on page: any SignInPage) async {
        let kind: ServiceKind
        switch step {
        case .signIn(let chosen): kind = chosen
        case .noLibraryIn(let account): kind = account.kind
        default: return
        }
        guard !isLooking else { return }
        isLooking = true
        do {
            let account = try await model.tryService(kind, server: server, hint: nil, on: page)
            isLooking = false
            if let account { await look(or: .noLibraryIn(account)) }
        } catch {
            isLooking = false
            if !(error is CancellationError) { self.error = model.text.text(for: error) }
        }
    }

    /// The library may only have been on its way.
    func lookAgain() async {
        switch step {
        case .noLibrary, .noLibraryIn: await look(or: step)
        default: break
        }
    }

    /// Goes on to the code if the place on trial has a library.
    private func look(or missing: Step) async {
        guard let service = model.service else { return }
        isLooking = true
        defer { isLooking = false }
        do { step = try await service.vaultExists() ? .code : missing } catch { self.error = model.text.text(for: error) }
    }

    // MARK: The code

    private var code: RecoveryCode? { RecoveryCode(typed) }

    var canContinue: Bool { step == .code && !isLooking && !typed.isEmpty }

    /// The devices that can stay, without this one.
    var candidates: [SyncDevice] { side.map { side in side.devices.filter { side.onEverySide.contains($0.id) && !$0.isThisDevice } } ?? [] }

    /// The devices that recovering removes.
    var removed: [SyncDevice] { candidates.filter { !keeping.contains($0.id) } }

    /// Checks the code and looks up the devices.
    func look() async {
        guard canContinue, let service = model.service else { return }
        guard let code else {
            error = "That isn’t a whole recovery code. Check it and try again."
            return
        }
        isLooking = true
        defer { isLooking = false }
        do {
            sides = try await service.keyringSides(with: code)
            guard !sides.isEmpty else { throw SyncError.wrongCode }
            if sides.count > 1 { step = .sides } else if let only = sides.first { await pick(only) }
        } catch SyncError.notSetUp {
            error = "\(model.text.yoursFirst) has no \(model.app.name) library."
        } catch { self.error = model.text.text(for: error) }
    }

    func pick(_ side: KeyringSide) async {
        (self.side, keeping) = (side, [])
        if candidates.isEmpty { await askAboutContents() } else { step = .devices }
    }

    /// After the devices were chosen. None is removed without a question that
    /// names it.
    func chooseDevices() async {
        if removed.isEmpty { await askAboutContents() } else { asksAboutRemoving = true }
    }

    /// Once it's clear which devices stay.
    func askAboutContents() async {
        guard let service = model.service else { return }
        let question = await service.joinQuestion()
        if question == .none { recover(keepingEdits: true) } else { step = .question(question) }
    }

    func recover(keepingEdits: Bool) {
        self.keepingEdits = keepingEdits
        recover()
    }

    func recover(acceptingLosses: Bool = false) {
        guard let code, let side, let service = model.service else { return }
        step = .working
        task = Task { [weak self] in await self?.model.holdingPlace { await self?.recover(service, code, side, acceptingLosses) } }
    }

    /// Waits until `recover` is through.
    func finished() async { await task?.value }

    private func recover(_ service: any SyncService, _ code: RecoveryCode, _ side: KeyringSide, _ acceptingLosses: Bool) async {
        do {
            try await model.holdingPhase {
                let wasIn = await Self.isIn(service)
                do {
                    _ = try await service.recover(with: code, keeping: keeping, keepingEdits: keepingEdits, side: sides.count > 1 || namesSide ? side.id : nil, acceptingLosses: acceptingLosses)
                } catch {
                    // It may have failed or been canceled after the library was
                    // recovered. The next sync does the rest.
                    guard !wasIn, await Self.isIn(service) else { throw error }
                }
            }
            step = .done
            await model.changedVault(joined: true)
        } catch is CancellationError { back() } catch SyncError.incomplete {
            back()
            isIncomplete = true
        } catch SyncError.keyringIncomplete where !namesSide {
            // It goes on without what's missing only if the person says so.
            namesSide = true
            back()
            isIncomplete = true
        } catch {
            guard !Task.isCancelled else { return back() }
            self.error = model.text.text(for: error)
            // The sides may no longer be what was picked from.
            if [.notOnEverySide(""), .keyringStalemate, .wrongCode].contains(where: { Self.isSame($0, error) }) { reset() } else { back() }
        }
    }

    private static func isIn(_ service: any SyncService) async -> Bool { [.on, .catchingUp].contains(await service.phase) }

    private static func isSame(_ expected: SyncError, _ error: any Error) -> Bool {
        if case .notOnEverySide = expected, case .notOnEverySide? = error as? SyncError { return true }
        return expected == error as? SyncError
    }

    private func back() { step = candidates.isEmpty ? .code : .devices }
    private func reset() { (step, sides, side, keeping, namesSide) = (.code, [], nil, [], false) }

    /// Stops a recovery that is running. The library is then as before.
    func cancel() { if step == .working { task?.cancel() } }
}
