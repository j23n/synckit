import Foundation
import Observation
import SyncKit

// The steps behind the sheets, without any views. Each is made when its sheet
// opens, and `cancel()` is called when the person leaves it.

/// Adds this device to a library, with the code that another device shows.
@Observable
@MainActor
final class JoinFlow {
    enum Step: Equatable {
        case code
        /// Where the library is. A typed code doesn't say it.
        case place
        /// The library is in a folder, which the person has to pick here, too.
        /// The scanned code says which one.
        case folder(PairingCode.Folder?)
        /// The folder that they picked has no library.
        case noLibrary(SyncFolder, PairingCode.Folder?)
        /// What to do with what's here.
        case question(SyncJoinQuestion)
        /// Looking for the other device.
        case looking
        /// It still looks, but nothing came for a while. The code may be a
        /// wrong one, which only the person can tell. Its groups.
        case stillLooking([String])
        /// Both devices show it. The person says whether they're the same.
        case number(String)
        /// The person has to confirm it on the other device, too.
        case approval
        case different
        /// The person didn't add it on the other device.
        case refused
        case joined
    }

    var typed = ""
    var error: String?
    private(set) var step = Step.code
    private(set) var isWorking = false

    @ObservationIgnored private let model: SyncModel
    @ObservationIgnored private var code: PairingCode?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The code that the person was asked to compare.
    @ObservationIgnored private var doubted: PairingCode?

    /// How long the other device may take to answer before the person is asked
    /// to check the code. iCloud often needs a few seconds, and a folder longer.
    static let patience: TimeInterval = 30

    init(_ model: SyncModel, step: Step = .code) { (self.model, self.step) = (model, step) }

    var canContinue: Bool { step == .code && !isWorking && typed.filter { !$0.isWhitespace && $0 != "-" }.count >= 20 }

    /// Reads what the person typed. A code that looks mistyped goes on when
    /// they enter it a second time.
    func submit() async {
        guard canContinue, let service = model.service else { return }
        if let code = PairingCode(typed, app: await service.appID), code.isLikelyMistyped, code != doubted {
            doubted = code
            error = "That code seems to have a typing mistake. Compare it with the one on the other device. If it’s the same there, choose Continue again."
            return
        }
        if await !use(typed) { error = "That isn’t a code from \(model.app.name). Check it and try again." }
    }

    /// Goes on with a typed or scanned code. `false` when it can't be one.
    @discardableResult
    func use(_ text: String) async -> Bool {
        guard step == .code, !isWorking, let service = model.service else { return false }
        isWorking = true
        defer { isWorking = false }
        guard let code = PairingCode(text, app: await service.appID) else { return false }
        if let earlier = self.code, earlier != code { await service.cancelJoining() }
        self.code = code
        switch await place(of: code, service) {
        case .here: await ask(service)
        case .unknown: step = .place
        case .folder: step = .folder(code.folder)
        case .elsewhere(let reason): error = reason
        }
        return true
    }

    private func ask(_ service: any SyncService) async {
        let question = await service.joinQuestion()
        if question == .none { begin(keepingEdits: true) } else { step = .question(question) }
    }

    // MARK: Where the library is

    private enum Place { case here, unknown, folder, elsewhere(String) }

    /// Goes to iCloud if the library is there, and finds out whether the person
    /// has to pick a folder.
    private func place(of code: PairingCode, _ service: any SyncService) async -> Place {
        await model.refresh()
        let status = model.status, isHere = status.folder != nil
        guard status.mayUseFolder else {
            return code.folder == nil ? .here : .elsewhere("That library syncs through a folder. This version of \(model.app.name) can’t do that.")
        }
        let isThere = code.folder != nil
        guard model.mayChangePlace else {
            return !code.isScanned || isThere == isHere ? .here : .elsewhere("That library syncs through \(isThere ? "a folder" : "iCloud"), and this \(model.text.device) through \(isHere ? "a folder" : "iCloud"). Turn off sync here first, then join.")
        }
        guard code.isScanned else { return status.hasCloud ? .unknown : .folder }
        guard isThere || status.hasCloud else { return .elsewhere("That library syncs through iCloud. This copy of \(model.app.name) can’t use it.") }
        guard isThere else {
            await model.tryCloud()
            return .here
        }
        // Such as one that this device turned sync off in.
        guard isHere, code.folder.map({ $0.name == status.folder?.picked }) ?? true, (try? await service.vaultExists()) == true else { return .folder }
        return .here
    }

    func chooseCloud() async {
        guard step == .place, let service = model.service else { return }
        await model.tryCloud()
        await ask(service)
    }

    func chooseFolder() { if step == .place { step = .folder(nil) } }

    func choose(_ folder: URL) async {
        guard !isWorking else { return }
        do {
            guard let folder = try await model.tryFolder(folder) else { return }
            await look(in: folder)
        } catch { self.error = model.text.text(for: error) }
    }

    /// The library may only have been on its way.
    func lookAgain() async { if case .noLibrary(let folder, _) = step { await look(in: folder) } }

    private func look(in folder: SyncFolder) async {
        guard let service = model.service, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            if try await service.vaultExists() { await ask(service) } else { step = .noLibrary(folder, code?.folder) }
        } catch { self.error = model.text.text(for: error) }
    }

    // MARK: Joining

    /// - Parameter keepingEdits: whether what's here goes into the library.
    func begin(keepingEdits: Bool) {
        guard let code, let service = model.service else { return }
        step = .looking
        task?.cancel()
        task = Task { [weak self] in await self?.join(service, code, keepingEdits) }
    }

    private func join(_ service: any SyncService, _ code: PairingCode, _ keepingEdits: Bool) async {
        await model.holdingPlace {
            guard await model.holdingPhase({ await self.pair(service, code, keepingEdits) }) else { return }
            step = .joined
            await model.changedVault(joined: true)
        }
    }

    /// Whether this device joined.
    private func pair(_ service: any SyncService, _ code: PairingCode, _ keepingEdits: Bool) async -> Bool {
        var hasAsked = false, startedAt: Date?
        while !Task.isCancelled {
            do {
                if !hasAsked {
                    // Files that only the library it leaves has would be lost.
                    if await service.phase == .on { try await service.fetchEverything() }
                    startedAt = startedAt ?? model.clock()
                    try await service.requestToJoin(with: code, keepingEdits: keepingEdits)
                    hasAsked = true
                }
                let progress = try await service.continueJoining(with: code)
                // It counts, even if the person left meanwhile.
                if progress == .joined { return true }
                guard !Task.isCancelled else { return false }
                switch progress {
                case .waiting: break
                // The person may have confirmed it while this ran.
                case .confirm(let number): if step != .approval { step = .number(number) }
                case .waitingForApproval: step = .approval
                case .refused:
                    step = .refused
                    return false
                case .joined: return true
                }
            } catch ObjectStoreError.unavailable(let reason) where ![CloudKitObjectStore.signedOut, CloudKitObjectStore.storageFull, SyncPlaceStore.folderGone].contains(reason) {
                // Offline for a moment.
            } catch {
                guard !Task.isCancelled else { return false }
                await service.cancelJoining()
                step = .code
                self.error = model.text.text(for: error)
                return false
            }
            if step == .looking, !Task.isCancelled, let startedAt, model.clock().timeIntervalSince(startedAt) >= Self.patience {
                step = .stillLooking(code.groups)
            }
            try? await Task.sleep(for: model.pairingInterval)
        }
        return false
    }

    /// Goes back to the code from ``Step/stillLooking(_:)``. The other device
    /// may have seen this one already, so the same code goes on where it was.
    func enterAgain() {
        guard case .stillLooking = step else { return }
        task?.cancel()
        step = .code
    }

    /// The person says that both devices show the same number.
    func confirm() async {
        guard case .number = step, let code, let service = model.service else { return }
        step = .approval
        do { try await service.confirmJoining(with: code) } catch {
            // The other device said no just before.
            guard step == .approval else { return }
            await stop(at: .code)
            self.error = model.text.text(for: error)
        }
    }

    func isDifferent() async { await stop(at: .different) }

    /// Starts again with another code.
    func restart() { (step, typed, code) = (.code, "", nil) }

    /// How the person finds the folder again on the new device.
    static func folder(_ folder: SyncFolder?) -> PairingCode.Folder? { folder.map { .init(name: $0.picked, place: $0.place ?? "") } }

    func cancel() async {
        guard step != .joined else { return }
        await stop(at: .code)
    }

    private func stop(at step: Step) async {
        task?.cancel()
        self.step = step
        await model.service?.cancelJoining()
    }
}

/// Shows a code for a new device, and adds the device.
@Observable
@MainActor
final class AddDeviceFlow {
    struct New: Equatable {
        var name: String
        var kind: String
        var number: String
    }

    enum Step: Equatable {
        case code(PairingCode)
        case expired
        /// The new device has the code. Both show the number.
        case number(New)
        case added(String)
    }

    private(set) var step: Step?
    private(set) var isWorking = false
    var error: String?

    @ObservationIgnored private let model: SyncModel
    @ObservationIgnored private var code: PairingCode?
    @ObservationIgnored private var request: JoinRequest?
    @ObservationIgnored private var offeredAt = Date()
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ model: SyncModel, step: Step? = nil) { (self.model, self.step) = (model, step) }

    /// Shows a new code, which makes an earlier one useless.
    func begin() async {
        guard let service = model.service else { return }
        await withdraw()
        let new = PairingCode(app: await service.appID, folder: JoinFlow.folder(model.status.folder)), now = model.clock()
        (code, request, offeredAt, step) = (new, nil, now, .code(new))
        task = Task { [weak self] in await self?.wait(service, for: new, now) }
    }

    private func wait(_ service: any SyncService, for code: PairingCode, _ offeredAt: Date) async {
        while !Task.isCancelled {
            do {
                if let request = try await service.joinRequest(for: code, offeredAt: offeredAt) {
                    guard !Task.isCancelled else { return }
                    self.request = request
                    step = .number(New(name: request.name, kind: request.kind, number: request.confirmation))
                    return
                }
            } catch SyncError.codeExpired {
                if !Task.isCancelled { step = .expired }
                return
            } catch SyncError.notReady {
                // It waits for something that the store doesn't show yet.
                await model.sync()
            } catch is ObjectStoreError {
                // Offline for a moment.
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error as? SyncError == .untrusted("commit") || error as? SyncError == .untrusted("request")
                    ? "Something else used the code, so it doesn’t count any more. Try again with a new one." : model.text.text(for: error)
                step = .expired
                return
            }
            try? await Task.sleep(for: model.pairingInterval)
        }
    }

    func approve() async {
        guard case .number(let new) = step, let request, let code, let service = model.service, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        guard await model.confirmsOwner("Add “\(new.name)” to your devices") else { return }
        do {
            try await service.approve(request, for: code, offeredAt: offeredAt)
            step = .added(new.name)
            await model.sync()
        } catch {
            self.error = model.text.text(for: error)
            // Without a connection, the same device can be approved again.
            if !(error is ObjectStoreError) { await begin() }
        }
    }

    /// Different numbers, or the person left.
    func cancel() async {
        if case .added = step { return }
        await withdraw()
    }

    private func withdraw() async {
        task?.cancel()
        guard let code, let service = model.service else { return }
        self.code = nil
        try? await service.cancelOffer(code)
    }
}
