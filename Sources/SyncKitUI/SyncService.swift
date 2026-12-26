import Foundation
import SyncKit

/// What the shared screens need from an app's library. Each app implements it
/// once, on whatever wraps its ``SyncEngine``.
///
/// With ``engine``, everything has a default. An app replaces those where it
/// has to do more, such as to hand over edits before a device joins.
///
/// ``SyncModel`` calls it, and shows what it throws. A method doesn't show
/// anything itself.
public protocol SyncService: Sendable {
    /// The engine that the defaults use.
    var engine: SyncEngine { get async }

    /// The ID of the app's ``SyncApp``, which its pairing codes are for.
    var appID: String { get async }

    /// The store, when it's iCloud's. `nil` for another one, such as a folder
    /// in a test build, or none.
    var cloud: CloudKitObjectStore? { get async }

    /// The engine's store, in an app that lets the person sync through a folder
    /// or a storage service instead of iCloud. `nil` for one that doesn't, and
    /// then the screens never speak of them.
    var places: SyncPlaceStore? { get async }

    /// Whether this build has a store. A build that isn't signed for iCloud has
    /// none. It must not make a ``CloudKitObjectStore``, because CloudKit stops
    /// the app then: it gives the engine a store that always throws
    /// ``ObjectStoreError/unavailable(_:)``, and returns `false` here. With ``places``, that says it.
    var hasStore: Bool { get async }

    // MARK: The library

    /// What's on this device, or `nil` when there's nothing to lose.
    func contents() async -> SyncContents?

    /// What the app keeps on this device outside SyncKit's folder, such as a
    /// database of its own or previews. ``SyncView`` adds it to the size of
    /// that folder, with a row for each. None by default.
    func ownStorage() async -> [SyncStoragePart]

    /// How much room SyncKit's folder takes on this device.
    func localSize() async -> LocalSize

    /// What the person calls an entity, or `nil` when the app can't tell.
    func title(of id: EntityID) async -> String?

    /// Works the app's own tables or files out again from what a report says
    /// changed. The report counts as handled once this returns.
    func apply(_ report: SyncReport) async throws

    /// Reads the whole library again, after this device joined another one or
    /// recovered it.
    func reload() async throws

    /// Asked each time before this device joins or recovers a library.
    func joinQuestion() async -> SyncJoinQuestion

    // MARK: Files

    /// Sends and fetches the files that are missing. It may take hours, and
    /// runs while the app goes on syncing. An app that fetches files does it
    /// here too.
    func transfer() async throws

    /// How many of them are left. Asked every few seconds during a transfer.
    func transfers() async -> SyncTransfers

    /// Fetches every file that is only in the store, before this device leaves
    /// a library that has them.
    func fetchEverything() async throws

    /// How many files are only in the store, and would be lost with it.
    func filesElsewhere() async -> Int

    // MARK: SyncKit

    var phase: SyncEngine.Phase { get async }
    var lastSynced: Date? { get async }
    var recoveryCodeSavedAt: Date? { get async }
    func devices() async -> [SyncDevice]
    func deviceName(_ id: String) async -> String?

    /// Syncs once, and applies what came.
    func sync() async throws -> SyncReport
    func vaultExists() async throws -> Bool
    /// Whether another store has the library that this device is in.
    func isLibrary(in other: any ObjectStore) async throws -> Bool
    /// Sets sync up, without the first sync: that one sends the whole library,
    /// and the person shouldn't wait for it. ``SyncModel`` runs it afterwards.
    func start(savedCode code: RecoveryCode, besidesOthers: Bool) async throws
    /// Sets sync up again with a new code, on a device that is in the library.
    func startOver(savedCode code: RecoveryCode) async throws
    /// Takes this device out of the library. What's on it stays. The files that
    /// are only in the store were fetched before, unless the person didn't want
    /// that.
    func turnOff() async throws

    func requestToJoin(with code: PairingCode, keepingEdits: Bool) async throws
    func continueJoining(with code: PairingCode) async throws -> JoinProgress
    func confirmJoining(with code: PairingCode) async throws
    func cancelJoining() async

    func joinRequest(for code: PairingCode, offeredAt: Date) async throws -> JoinRequest?
    func approve(_ request: JoinRequest, for code: PairingCode, offeredAt: Date) async throws
    func cancelOffer(_ code: PairingCode) async throws

    func remove(_ device: String) async throws -> SyncReport
    func trust(_ device: String) async throws
    func giveUpOtherSides() async throws
    /// Goes on after ``CloudDataCleared`` or ``CloudAccountChanged``.
    func startAgain() async throws

    func keyringSides(with code: RecoveryCode) async throws -> [KeyringSide]
    func recover(with code: RecoveryCode, keeping: Set<String>, keepingEdits: Bool, side: String?, acceptingLosses: Bool) async throws -> SyncReport
    func changeRecoveryCode(from current: RecoveryCode, to new: RecoveryCode) async throws
    /// The person has read that another device changed the recovery code.
    func acknowledgeCodeChange() async throws

    /// Entities that came back after they were deleted.
    func returned() async throws -> Set<EntityID>
    func revival(of id: EntityID) async throws -> Revival?
    func keep(_ id: EntityID) async throws
    /// Deletes an entity that came back, in the app's own tables too.
    func delete(_ id: EntityID) async throws

    // MARK: Errors

    /// Told about each sync and each transfer that didn't work, for the app's
    /// log. The screens say it already. It's tried again by itself, so without
    /// a connection this comes every minute.
    func failed(_ work: SyncWork, _ error: any Error) async
}

/// What runs by itself, and can fail while nobody is looking.
public enum SyncWork: Sendable, Equatable {
    /// Syncing, or looking whether there is a library before sync is on.
    case sync
    /// Sending and fetching files.
    case transfer
}

extension SyncService {
    public var appID: String { get async { await engine.app.id } }
    public var places: SyncPlaceStore? { get async { nil } }
    public var hasStore: Bool { get async { await places?.hasStore ?? true } }

    public func ownStorage() async -> [SyncStoragePart] { [] }
    public func localSize() async -> LocalSize { await engine.localSize() }
    public func title(of id: EntityID) async -> String? { nil }
    public func reload() async throws {}

    public func joinQuestion() async -> SyncJoinQuestion {
        guard await phase == .off, let contents = await contents() else { return .none }
        return .addOrRemove(contents)
    }

    public func transfer() async throws { try await engine.uploadBlobs() }
    public func transfers() async -> SyncTransfers { SyncTransfers(uploadsLeft: (try? await engine.blobsToUpload().count) ?? 0) }

    public func fetchEverything() async throws {
        let engine = await engine
        for blob in try await engine.blobsElsewhere() {
            // One that can't be read here isn't lost: another device may bring
            // it.
            do { try await engine.download(blob) } catch is SyncError {}
        }
    }

    public func filesElsewhere() async -> Int { (try? await engine.blobsElsewhere().count) ?? 0 }

    public var phase: SyncEngine.Phase { get async { await engine.phase } }
    public var lastSynced: Date? { get async { await engine.lastSynced } }
    public var recoveryCodeSavedAt: Date? { get async { await engine.recoveryCodeSavedAt } }
    public func devices() async -> [SyncDevice] { await engine.devices() }
    public func deviceName(_ id: String) async -> String? { await engine.writer(id)?.name }

    public func sync() async throws -> SyncReport {
        let engine = await engine
        do {
            let report = try await engine.sync()
            try await handle(report)
            return report
        } catch {
            // Some of it may have been done.
            if let partial = try? await engine.unhandledChanges() { try? await handle(partial) }
            throw error
        }
    }

    /// Applies a report, and notes that it was, except for what the person
    /// still has to read.
    public func handle(_ report: SyncReport) async throws {
        try await apply(report)
        var applied = report
        applied.recoveryCodeChanged = false
        try await engine.handled(applied)
    }

    public func vaultExists() async throws -> Bool { try await engine.vaultExists() }
    public func isLibrary(in other: any ObjectStore) async throws -> Bool { try await engine.isVault(in: other) }
    public func start(savedCode code: RecoveryCode, besidesOthers: Bool) async throws { try await engine.start(savedCode: code, besidesOthers: besidesOthers, syncs: false) }

    public func startOver(savedCode code: RecoveryCode) async throws {
        var isStuck = false
        do { _ = try await sync() } catch SyncError.keyringStalemate { isStuck = true }
        // They show then that they were removed, and ask to be added again.
        // Where devices removed each other, only the recovery code could do that.
        if !isStuck { for device in await devices() where !device.isThisDevice { _ = try await remove(device.id) } }
        try await fetchEverything()
        try await start(savedCode: code, besidesOthers: true)
    }

    public func turnOff() async throws { try await engine.turnOff() }

    public func requestToJoin(with code: PairingCode, keepingEdits: Bool) async throws { try await engine.requestToJoin(with: code, keepingEdits: keepingEdits) }
    public func continueJoining(with code: PairingCode) async throws -> JoinProgress { try await engine.continueJoining(with: code) }
    public func confirmJoining(with code: PairingCode) async throws { try await engine.confirmJoining(with: code) }
    public func cancelJoining() async { await engine.cancelJoining() }

    public func joinRequest(for code: PairingCode, offeredAt: Date) async throws -> JoinRequest? { try await engine.joinRequest(for: code, offeredAt: offeredAt) }
    public func approve(_ request: JoinRequest, for code: PairingCode, offeredAt: Date) async throws {
        try await engine.approve(request, for: code, offeredAt: offeredAt)
    }
    public func cancelOffer(_ code: PairingCode) async throws { try await engine.cancelOffer(code) }

    public func remove(_ device: String) async throws -> SyncReport {
        let report = try await engine.remove(device)
        try await handle(report)
        return report
    }

    public func trust(_ device: String) async throws { try await engine.trust(device) }
    public func giveUpOtherSides() async throws { try await engine.giveUpOtherSides() }

    public func startAgain() async throws {
        if let places = await places, places.serviceKind != nil { return try await places.startAgain() }
        guard let cloud = await cloud else { return }
        try await cloud.startAgain()
        // Pushes belong to the data that was deleted, or to the old account.
        try? await cloud.subscribe()
    }

    public func keyringSides(with code: RecoveryCode) async throws -> [KeyringSide] { try await engine.keyringSides(with: code) }

    public func recover(with code: RecoveryCode, keeping: Set<String>, keepingEdits: Bool, side: String?, acceptingLosses: Bool) async throws -> SyncReport {
        let report = try await engine.recover(with: code, keeping: keeping, keepingEdits: keepingEdits, side: side, acceptingLosses: acceptingLosses)
        try await handle(report)
        return report
    }

    public func changeRecoveryCode(from current: RecoveryCode, to new: RecoveryCode) async throws { try await engine.changeRecoveryCode(from: current, to: new) }

    public func acknowledgeCodeChange() async throws {
        var read = SyncReport()
        read.recoveryCodeChanged = true
        try await engine.handled(read)
    }

    public func returned() async throws -> Set<EntityID> { try await engine.returned() }
    public func revival(of id: EntityID) async throws -> Revival? { try await engine.revival(of: id) }
    public func keep(_ id: EntityID) async throws { try await engine.keep(id) }

    public func delete(_ id: EntityID) async throws {
        try await engine.delete(id)
        var report = SyncReport()
        report.changed = [id]
        try await apply(report)
    }

    public func failed(_ work: SyncWork, _ error: any Error) async {}
}
