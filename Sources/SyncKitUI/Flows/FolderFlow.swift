import Foundation
import Observation
import SyncKit

/// Turns on sync in another place than iCloud: the person picks a folder or
/// signs in to a storage service and sees what it means, and then saves the
/// recovery code as they do for iCloud.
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
        /// What a service can and can't do, before the person signs in.
        case signIn(ServiceKind)
        /// Whether to use the account that they signed in to.
        case account(ServiceAccount)
        /// There's a library in it already.
        case libraryIn(ServiceAccount)
        /// The recovery code (``NewCodeFlow``).
        case code
    }

    private(set) var step = Step.place
    private(set) var isWorking = false
    /// How many bytes the account has left. `nil` when it doesn't say.
    private(set) var roomLeft: Int64?
    var error: String?

    @ObservationIgnored private let model: SyncModel

    /// Without a `step`, it begins with the list of places, if there are several.
    init(_ model: SyncModel, step: Step? = nil, roomLeft: Int64? = nil) {
        (self.model, self.step, self.roomLeft) = (model, step ?? (model.status.hasSeveralPlaces ? .place : .about), roomLeft)
    }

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

    // MARK: A service

    func choose(_ kind: ServiceKind) { step = .signIn(kind) }

    /// - Parameter server: the address that the person typed, for Nextcloud.
    func signIn(server: String = "", on page: any SignInPage) async {
        let kind: ServiceKind
        switch step {
        case .signIn(let chosen): kind = chosen
        case .account(let account), .libraryIn(let account): kind = account.kind
        default: return
        }
        guard !isWorking, let service = model.service else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            guard let account = try await model.tryService(kind, server: server, hint: nil, on: page) else { return }
            roomLeft = await model.roomLeft()
            step = try await service.vaultExists() ? .libraryIn(account) : .account(account)
        } catch is CancellationError {} catch { self.error = model.text.text(for: error) }
    }

    func useAccount() { if case .account = step { step = .code } }

    /// Whether what's here doesn't fit into the account.
    var isTooSmall: Bool { if let roomLeft, let bytes = model.status.contents?.bytes { roomLeft < bytes } else { false } }
}
