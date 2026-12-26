import Foundation
import Observation
import SyncKit

/// Turns on sync in another place than iCloud, which is a folder: the person
/// picks it and sees what it means, and then saves the recovery code as they do for iCloud.
@Observable
@MainActor
final class FolderFlow {
    enum Step: Equatable {
        /// Which kind of place.
        case place
        /// What a folder can and can't do.
        case about
        /// Whether to use the folder that they picked.
        case check(SyncFolder)
        /// There's a library in it already.
        case library(SyncFolder)
        /// The recovery code (``NewCodeFlow``).
        case code
    }

    private(set) var step = Step.place
    private(set) var isWorking = false
    var error: String?

    @ObservationIgnored private let model: SyncModel

    /// Without a `step`, it begins with the list of places, if there are several.
    init(_ model: SyncModel, step: Step? = nil) { (self.model, self.step) = (model, step ?? (model.status.hasSeveralPlaces ? .place : .about)) }

    func chooseFolder() { step = .about }
    func choosePlace() { step = .place }

    func choose(_ folder: URL) async {
        guard !isWorking, let service = model.service else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            guard let folder = try await model.tryFolder(folder) else { return }
            step = try await service.vaultExists() ? .library(folder) : .check(folder)
        } catch { self.error = model.text.text(for: error) }
    }

    func useFolder() { if case .check = step { step = .code } }
}
