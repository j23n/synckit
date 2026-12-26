import Foundation
import Observation
import SyncKit

/// Turns sync off on this device, once the files that are only in the store are
/// here.
@Observable
@MainActor
final class TurnOffFlow {
    enum Step: Equatable {
        case question
        case fetching
        /// They aren't all here: they can't be reached now, or the person
        /// doesn't want to wait.
        case missing
        case done
    }

    private(set) var step = Step.question
    /// How many files are only in the store.
    private(set) var filesLeft = 0
    private(set) var isWorking = false
    var error: String?

    @ObservationIgnored private let model: SyncModel
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ model: SyncModel) { self.model = model }

    /// For previews and pictures.
    init(_ model: SyncModel, step: Step, filesLeft: Int = 0) { (self.model, self.step, self.filesLeft) = (model, step, filesLeft) }

    /// Whether the library is on no other device.
    var isAlone: Bool { model.isAlone }

    /// Counts the files, for the question.
    func count() async { if let service = model.service { filesLeft = await service.filesElsewhere() } }

    /// After the person said yes.
    func begin() async {
        guard step == .question, !isWorking, let service = model.service else { return }
        isWorking = true
        defer { isWorking = false }
        guard await model.confirmsOwner("Turn off sync on this \(model.text.device)") else { return }
        // The others get the last changes, if they can. Those stay here either
        // way.
        await model.sync()
        await count()
        if filesLeft > 0 { fetch() } else { await turnOff(service) }
    }

    /// Fetches what's missing, then turns sync off.
    func fetch() {
        guard step != .fetching, step != .done, let service = model.service else { return }
        step = .fetching
        task = Task { [weak self] in await self?.fetch(service) }
    }

    /// Waits until `fetch` is through.
    func finished() async { await task?.value }

    private func fetch(_ service: any SyncService) async {
        let counting = Task { [weak self] in
            while !Task.isCancelled {
                await self?.count()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        var failure: (any Error)?
        do { try await service.fetchEverything() } catch { failure = error }
        counting.cancel()
        guard !Task.isCancelled else { return }
        await count()
        guard !Task.isCancelled else { return }
        if filesLeft == 0 { return await turnOff(service) }
        step = .missing
        if let failure { error = model.text.text(for: failure) }
    }

    func stopFetching() {
        guard step == .fetching else { return }
        task?.cancel()
        step = .missing
    }

    /// Goes on without the files that aren't here.
    func turnOffAnyway() async {
        guard step == .missing, !isWorking, let service = model.service else { return }
        isWorking = true
        defer { isWorking = false }
        await turnOff(service)
    }

    private func turnOff(_ service: any SyncService) async {
        let wasAlone = isAlone
        do { try await service.turnOff() } catch {
            self.error = model.text.text(for: error)
            if step == .fetching { step = .missing }
            return
        }
        step = .done
        await model.turnedOff(wasAlone: wasAlone)
    }

    func cancel() { task?.cancel() }
}
