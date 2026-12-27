import Foundation
import Observation
import SyncKit

/// Runs sync for an app, and holds what the shared screens show.
///
/// Make one when the library is open, call ``start()``, and pass it to
/// ``SyncView``, ``SyncWelcomeView`` and the others. Call ``requestSync()``
/// after an edit and when a push arrives, and ``setActive(_:)`` when the app
/// comes to the front or leaves it.
@Observable
@MainActor
public final class SyncModel {
    public let app: SyncAppInfo

    /// The app's own cards at the top of ``SyncView``, such as a conflict that
    /// needs an answer. They count in ``badge``.
    public var appCards: [SyncCard] = []
    /// How many things in the app's own sections of ``SyncView`` need the
    /// person. They count in ``badge``.
    public var appQuestions = 0

    /// Where the library is while sync is off, when it isn't only on this
    /// device, such as `Your library is in iCloud Drive.` A whole sentence. The
    /// screens say it instead of `Your music is only on this iPhone.` It can also
    /// say why sync that was on before has to be turned on again.
    public var libraryPlace: String?

    /// How many things need the person, for a dot on the way to ``SyncView``.
    public var badge: Int { cards.count + appCards.count + appQuestions }

    /// Whether this device is in a synced library. Until then, the library is
    /// only here.
    public var isOn: Bool { status.phase == .on || status.phase == .catchingUp }

    /// Whether this device just joined and is still reading the library.
    /// Entities can't be edited until it's done. ``SyncArrivalView`` says so.
    public var isGettingLibrary: Bool { status.phase == .catchingUp }

    /// Whether sync is on, but hasn't been through once. It sends the whole
    /// library then, which can take minutes, and files only go up afterwards.
    public var isFirstSync: Bool { status.phase == .on && status.lastSynced == nil }

    /// Whether edits wait until the person answers.
    public var isPaused: Bool {
        !status.report.heldFor.isEmpty || status.phase == .removed || status.trouble?.hasCard == true
    }

    /// Whether the place in use has a library that this device could
    /// join, on the first launch. `nil` while that isn't known.
    public var foundLibrary: Bool? { status.phase == .off ? status.vaultExists : false }

    public private(set) var isSyncing = false

    /// The first line of ``SyncView``, such as `Up to date` or why the last
    /// sync didn't work. `nil` while sync is off or this device was removed.
    public var headline: SyncHeadline? {
        guard isOn else { return nil }
        return SyncHeadline(status, isSyncing: isSyncing, isPaused: isPaused, questions: badge, now: clock(), text: text)
    }

    /// How sync is, for a sidebar or the settings. `SyncStatusRow` shows it.
    public var summary: SyncSummary { SyncSummary(status, headline: headline, badge: badge, text: text, hasPlace: libraryPlace != nil) }

    /// The files that are still on their way, as the service last said.
    public var transfers: SyncTransfers { status.transfers }

    /// Whether ``start()`` has read what's here.
    public private(set) var hasStarted = false

    private(set) var status = SyncStatus()
    /// What the library takes on this device. `nil` until a page that shows it
    /// has measured it.
    private(set) var storage: SyncStorage?
    /// What the last tap ran into, for an alert.
    var problem: String?

    /// What the shared screens say, also about an error that the app ran into.
    public var text: SyncText { SyncText(app: app, device: device, folder: status.folder, service: status.service) }
    let device: String
    let service: (any SyncService)?
    @ObservationIgnored private var signingIn: Task<Void, Never>?
    @ObservationIgnored let clock: @Sendable () -> Date
    @ObservationIgnored let confirmsOwner: @MainActor (String) async -> Bool
    /// How often the steps look for the other device's answer.
    @ObservationIgnored let pairingInterval: Duration

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var isWanted = false
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var transferTask: Task<Void, Never>?
    /// How many steps that join or recover a library are running.
    @ObservationIgnored private var phaseHolds = 0
    /// How many steps are running that use a place on trial.
    @ObservationIgnored private var placeHolds = 0
    /// Whether the person left the trial while one of them ran.
    @ObservationIgnored private var isTrialOver = false

    /// How long to wait after an edit, for the next one.
    private static let pause: Duration = .seconds(2)
    /// How often to look for what other devices wrote, while the app is open.
    private static let interval: Duration = .seconds(60)
    /// How long ``SyncOfferView`` stays away after Not Now.
    static let offerPause: TimeInterval = 30 * 86400
    /// The same for its card that says that the storage is full.
    static let fullPause: TimeInterval = 7 * 86400
    /// From this size on, turning on sync asks first whether iCloud has room.
    static let muchRoom: Int64 = 1_000_000_000

    private enum Key {
        static let since = "SyncKitUI.since", apart = "SyncKitUI.staysApart", apartFrom = "SyncKitUI.apartFrom"
        static let quiet = "SyncKitUI.quietKept", notNow = "SyncKitUI.notNow", turnedOff = "SyncKitUI.turnedOff", fullNotNow = "SyncKitUI.fullNotNow"
        static let uploads = "SyncKitUI.uploads", uploadsSince = "SyncKitUI.uploadsSince"
    }

    /// - Parameters:
    ///   - defaults: keeps what the person answered. It holds dates and random
    ///     IDs only.
    ///   - clock: the time that `Synced just now` and the like count from.
    ///     Another one than now is for a demo, or for pictures.
    public convenience init(app: SyncAppInfo, service: any SyncService, defaults: UserDefaults = .standard, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.init(app: app, service: service, defaults: defaults, device: SyncText.deviceNoun, clock: clock)
    }

    init(app: SyncAppInfo, service: (any SyncService)?, defaults: UserDefaults, device: String, pairingInterval: Duration = .seconds(2),
         clock: @escaping @Sendable () -> Date = { Date() }, confirmsOwner: @escaping @MainActor (String) async -> Bool = DeviceOwner.confirm) {
        self.app = app
        self.service = service
        self.defaults = defaults
        self.clock = clock
        self.pairingInterval = pairingInterval
        self.confirmsOwner = confirmsOwner
        self.device = device
        status.uploads.objects = defaults.integer(forKey: Key.uploads)
        status.uploadsSince = defaults.object(forKey: Key.uploadsSince) as? Date
        status.since = defaults.dictionary(forKey: Key.since) as? [String: Date] ?? [:]
        status.staysApart = defaults.bool(forKey: Key.apart)
        status.apartFrom = Set(defaults.stringArray(forKey: Key.apartFrom) ?? [])
        status.turnedOff = defaults.string(forKey: Key.turnedOff).flatMap(TurnedOff.init)
        status.quietKept = defaults.dictionary(forKey: Key.quiet) as? [String: Date] ?? [:]
    }

    /// Shows a status that nothing stands behind, for previews and pictures.
    init(app: SyncAppInfo, showing status: SyncStatus, storage: SyncStorage? = nil, device: String, now: Date) {
        self.app = app
        self.status = status
        self.storage = storage
        service = nil
        defaults = UserDefaults(suiteName: "SyncKitUI.pictures") ?? .standard
        clock = { now }
        pairingInterval = .seconds(2)
        confirmsOwner = { _ in false }
        self.device = device
        hasStarted = true
    }

    private var allCards: SyncCards { SyncCards(text: text, status: status, now: clock()) }
    var cards: [SyncCard] { allCards.all }
    var returnedItems: [ReturnedItem] { allCards.returnedItems }

    // MARK: Running

    /// Reads what's here, and looks for a library to join. Call it once the
    /// library is open.
    public func start() async {
        // The app may have been stopped in the middle of a step.
        await endTrial()
        await refresh()
        hasStarted = true
        await sync()
    }

    /// Syncs every minute while the app is in front.
    public func setActive(_ isActive: Bool) {
        loop?.cancel()
        loop = nil
        guard isActive, service != nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                // It's in a hurry until the library is here.
                try? await Task.sleep(for: self?.isGettingLibrary == true ? .seconds(3) : Self.interval)
            }
        }
    }

    /// Syncs shortly, together with what else changes meanwhile.
    public func requestSync() {
        requestTask?.cancel()
        requestTask = Task { [weak self] in
            try? await Task.sleep(for: Self.pause)
            if !Task.isCancelled { await self?.sync() }
        }
    }

    /// Syncs now. Before sync is on, it looks whether there is a library to join.
    public func sync() async {
        guard let service, await service.hasStore else {
            await refresh()
            return
        }
        guard !isSyncing else {
            // The one that's running may be past what this one is about.
            isWanted = true
            return
        }
        isSyncing = true
        isWanted = false
        switch await service.phase {
        case .off: await look(service)
        case .on, .catchingUp, .removed:
            do {
                note(try await service.sync())
                status.trouble = nil
                // The files reach the store again, too. They may take hours, and
                // only what they run into next is news.
                if status.transferTrouble?.endsWithSync == true { status.transferTrouble = nil }
            } catch SyncError.removed { status.trouble = nil } catch {
                // Not when sync was turned off meanwhile.
                if !(error is CancellationError), await service.phase != .off {
                    status.trouble = SyncTrouble(error, text)
                    noteUnreachable(error)
                    await service.failed(.sync, error)
                }
            }
        }
        await settle()
        await refresh()
        isSyncing = false
        transfer()
        if isWanted { requestSync() }
    }

    /// Syncs, and waits until the files are here and sent, too. Call it when a
    /// push arrives in the background: the system may stop the app as soon as it
    /// says that it's done. ``sync()`` leaves the files to go on by themselves.
    public func syncWithFiles() async {
        // One that is running may be past what the push is about.
        while isSyncing, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        guard !Task.isCancelled else { return }
        await sync()
        await transferTask?.value
    }

    /// Looks whether the store has a library, on a device that isn't in one.
    private func look(_ service: any SyncService) async {
        do {
            do { status.vaultExists = try await service.vaultExists() } catch is CloudAccountChanged {
                // This device has nothing in the old account, so there's
                // nothing to ask.
                try await service.startAgain()
                status.vaultExists = try await service.vaultExists()
            } catch is CloudDataCleared {
                try await service.startAgain()
                status.vaultExists = try await service.vaultExists()
            }
            status.trouble = nil
        } catch {
            status.vaultExists = nil
            guard !(error is CancellationError) else { return }
            status.trouble = SyncTrouble(error, text)
            await service.failed(.sync, error)
        }
    }

    /// Remembers since when a service hasn't answered. A sync that worked ends
    /// it.
    private func noteUnreachable(_ error: any Error) {
        guard case ObjectStoreError.unavailable(ServiceObjectStore.unreachable) = error, status.since[SyncCards.unreachable] == nil else { return }
        status.since[SyncCards.unreachable] = clock()
        defaults.set(status.since, forKey: Key.since)
    }

    private func note(_ report: SyncReport) {
        status.report = report
        status.since = SyncCards.since(status.since, after: report, now: clock())
        defaults.set(status.since, forKey: Key.since)
    }

    /// Reads the library's state again, and the names of what the cards are
    /// about.
    func refresh() async {
        guard let service else { return }
        var new = status
        new.hasStore = await service.hasStore
        let places = await service.places
        (new.mayUseFolder, new.folderName, new.hasCloud) = (places != nil, places?.folderName, places?.hasCloud ?? new.hasStore)
        new.folder = Self.folder(places, last: status.folder)
        new.services = places?.services?.available ?? []
        // One that can't be read from the Keychain now still counts.
        new.service = places?.serviceKind.map { kind in places?.account ?? (status.service?.kind == kind ? status.service : nil) ?? ServiceAccount(kind: kind, id: "", name: "") }
        new.phase = await service.phase
        new.devices = await service.devices().sorted { ($0.isThisDevice ? 0 : 1, $0.addedAt) < ($1.isThisDevice ? 0 : 1, $1.addedAt) }
        new.lastSynced = await service.lastSynced
        new.recoveryCodeSavedAt = await service.recoveryCodeSavedAt
        new.contents = await service.contents()
        new.transfers = new.phase == .off ? SyncTransfers() : await service.transfers()
        new.filesElsewhere = [.dataCleared, .accountChanged].contains(new.trouble) ? await service.filesElsewhere() : 0

        new.returned = [:]
        for id in (try? await service.returned()) ?? [] { new.returned[id] = try? await service.revival(of: id) }
        new.titles = [:]
        for id in new.report.tooLarge.union(new.returned.keys) { new.titles[id] = await service.title(of: id) }
        new.deviceNames = [:]
        let named = new.report.heldFor.union(new.report.waitingFor).union(new.report.behind).union(new.returned.values.flatMap { [$0.deletedOn, $0.editedOn] })
        for id in named { new.deviceNames[id] = await service.deviceName(id) }

        // The files go on beside this.
        (new.uploads, new.uploadsSince, new.transferTrouble) = (status.uploads, status.uploadsSince, status.transferTrouble)
        // What the person did meanwhile counts.
        (new.staysApart, new.apartFrom, new.quietKept, new.turnedOff) = (status.staysApart, status.apartFrom, status.quietKept, status.turnedOff)
        if phaseHolds > 0 { new.phase = status.phase }
        if new.turnedOff != nil, new.phase != .off {
            new.turnedOff = nil
            defaults.removeObject(forKey: Key.turnedOff)
        }
        if status != new { status = new }
    }

    /// Measures again what the library takes on this device. ``SyncView`` and
    /// ``SyncStorageRows`` do it when they appear and with each sync. Call it
    /// after the person freed up space.
    public func measureStorage() async {
        guard let service else { return }
        let new = SyncStorage(await service.localSize(), own: await service.ownStorage(), app: app)
        if storage != new { storage = new }
    }

    // MARK: The place

    /// The folder in use. One that can't be opened still counts, with what was
    /// known of it.
    private static func folder(_ places: SyncPlaceStore?, last: SyncFolder?) -> SyncFolder? {
        guard let places, places.isFolder else { return nil }
        return places.folder ?? last ?? SyncFolder(url: URL(fileURLWithPath: "/" + places.folderName), picked: "", place: nil, tellsUploads: false)
    }

    /// Whether the place can change: this device is in no library.
    var mayChangePlace: Bool { status.phase == .off || status.phase == .removed }

    /// Goes on with a folder that the person picked, until ``endTrial()``.
    func tryFolder(_ folder: URL) async throws -> SyncFolder? {
        guard mayChangePlace, let places = await service?.places else { return nil }
        try checkHolds()
        isTrialOver = false
        let folder = try places.tryFolder(folder)
        await changedPlace()
        return folder
    }

    private func checkHolds() throws {
        guard placeHolds == 0 else { throw ObjectStoreError.unavailable("The last step isn’t through yet. Try again in a moment.") }
    }

    /// Has the person sign in to a service, and goes on with that account until
    /// ``endTrial()``. Throws `CancellationError` when they left the page, or
    /// the step that opened it.
    func tryService(_ kind: ServiceKind, server: String, hint: String?, on page: any SignInPage) async throws -> ServiceAccount? {
        guard mayChangePlace, let places = await service?.places, let services = places.services else { return nil }
        let signedIn = try await services.signIn(to: kind, server: server, hint: hint, on: page)
        try Task.checkCancellation()
        try checkHolds()
        isTrialOver = false
        let account = try places.tryService(signedIn)
        await changedPlace()
        return account
    }

    /// Signs in with `work` until ``cancelSignIn()``.
    func runSignIn(_ work: @escaping @MainActor () async -> Void) {
        signingIn?.cancel()
        signingIn = Task { await work() }
    }

    /// Closes the service's page, when the person closed the step that opened
    /// it.
    func cancelSignIn() {
        signingIn?.cancel()
        signingIn = nil
    }

    /// How many bytes the account on trial has left. `nil` when it doesn't say.
    func roomLeft() async -> Int64? { try? await service?.places?.roomLeft() }

    /// Has the person sign in again to the account in use, or to the same
    /// library at another address. `false` when they left the page.
    func signInAgain(server: String, on page: any SignInPage) async -> Bool {
        guard let service, let places = await service.places, let services = places.services, let kind = places.serviceKind else { return false }
        let old = status.service
        do {
            let signedIn = try await services.signIn(to: kind, server: server, hint: old?.name, on: page)
            try Task.checkCancellation()
            guard try await places.replaceService(with: signedIn, if: { try await service.isLibrary(in: $0) }) else {
                throw SignInError.otherAccount(expected: old ?? signedIn.account, got: signedIn.account)
            }
        } catch is CancellationError { return false } catch {
            problem = text.text(for: error)
            return false
        }
        (status.trouble, status.transferTrouble) = (nil, nil)
        await sync()
        return true
    }

    /// Goes on with iCloud, until ``endTrial()``.
    func tryCloud() async {
        guard mayChangePlace, placeHolds == 0, let places = await service?.places, places.hasCloud, !places.isCloud else { return }
        isTrialOver = false
        places.tryCloud()
        await changedPlace()
    }

    private func changedPlace() async {
        status.vaultExists = nil
        (status.trouble, status.transferTrouble) = (nil, nil)
        await refresh()
    }

    /// Runs a step that puts this device in a library in the place on trial. The
    /// person may close its sheet meanwhile, and the place must not change then
    /// before it's clear whether the device is in.
    func holdingPlace<Result: Sendable>(_ work: () async throws -> Result) async rethrows -> Result {
        placeHolds += 1
        defer {
            placeHolds -= 1
            if placeHolds == 0, isTrialOver { Task { await endTrial() } }
        }
        return try await work()
    }

    /// Keeps the place on trial if this device is in a library there, and goes
    /// back to the one before if not. Call it when a sheet closes.
    func endTrial() async {
        guard let service, let places = await service.places, places.isOnTrial else { return }
        guard placeHolds == 0 else {
            isTrialOver = true
            return
        }
        isTrialOver = false
        if [.on, .catchingUp].contains(await service.phase) { return places.keep() }
        places.undo()
        await changedPlace()
        if hasStarted { await sync() }
    }

    /// Goes on with the folder that the person picked again, after the app
    /// couldn't open it. `false` when it isn't the right one.
    func replaceFolder(with folder: URL) async -> Bool {
        guard let service, let places = await service.places else { return false }
        do {
            guard try await places.replaceFolder(with: folder, if: { try await service.isLibrary(in: $0) }) else {
                problem = "That folder doesn’t have your library. Choose the one that has “\(places.folderName)” in it."
                return false
            }
        } catch {
            problem = text.text(for: error)
            return false
        }
        (status.trouble, status.transferTrouble) = (nil, nil)
        await sync()
        return true
    }

    /// Asks the folder what it hasn't sent on yet.
    private func settle() async {
        guard let service, let places = await service.places, places.isFolder, [.on, .catchingUp].contains(await service.phase) else { return note(SyncUploads()) }
        // It's asked again after the next sync.
        if let uploads = try? await places.settle() { note(uploads) }
    }

    private func note(_ uploads: SyncUploads) {
        let old = status.uploads.objects
        guard status.uploads != uploads || status.uploadsSince == nil && uploads.objects > 0 else { return }
        if uploads.objects == 0 { status.uploadsSince = nil } else if status.uploadsSince == nil || uploads.objects < old { status.uploadsSince = clock() }
        status.uploads = uploads
        defaults.set(uploads.objects, forKey: Key.uploads)
        defaults.set(status.uploadsSince, forKey: Key.uploadsSince)
    }

    /// How much room the library needs where it syncs through. When the app
    /// doesn't say, it's what the library takes here. `nil` until that's
    /// measured, and when there's nothing to upload.
    var roomNeeded: Int64? {
        guard let contents = status.contents else { return nil }
        return contents.bytes ?? storage?.total
    }

    /// Whether to ask the person to check their iCloud before sync is on. No app
    /// can see how much room is left there.
    var asksAboutRoom: Bool { roomNeeded.map { $0 >= Self.muchRoom } ?? false }

    // MARK: Files

    private func transfer() {
        guard transferTask == nil, status.phase == .on, let service else { return }
        transferTask = Task { [weak self] in
            await self?.transfer(with: service)
            self?.transferTask = nil
        }
    }

    private func transfer(with service: any SyncService) async {
        let before = status.transfers
        let counting = Task { [weak self] in
            var last = before
            while !Task.isCancelled {
                let transfers = await service.transfers()
                if !Task.isCancelled {
                    self?.status.transfers = transfers
                    // Some went up, so what stopped them last time is over.
                    if transfers.uploadsLeft < last.uploadsLeft { self?.status.transferTrouble = nil }
                }
                last = transfers
                try? await Task.sleep(for: .seconds(2))
            }
        }
        do {
            try await service.transfer()
            status.transferTrouble = nil
        } catch {
            if !(error is CancellationError), await service.phase != .off {
                status.transferTrouble = SyncTrouble(error, text)
                await service.failed(.transfer, error)
            }
        }
        counting.cancel()
        await settle()
        status.transfers = await service.transfers()
    }

    // MARK: Buttons

    /// Does what a card's button says, after its confirmation. Returns what to
    /// open for it, if anything.
    @discardableResult
    func perform(_ step: SyncStep) async -> SyncSheet? {
        switch step {
        case .join: return .join
        case .addDevice: return .addDevice
        case .settle: return .settle
        case .remove(let id): await remove(id)
        case .trust(let id): await run { try await $0.trust(id) }
        case .startAgain:
            guard await confirmsOwner(status.service.map { "Upload your library to \($0.kind.name) again" } ?? "Sync with this iCloud account") else { return nil }
            await run { try await $0.startAgain() }
        case .openCloudSettings: SystemSettings.openCloud()
        case .syncNow: await sync()
        case .chooseFolder: return .chooseFolder
        case .signIn: return .signIn
        case .manageStorage: if let kind = status.service?.kind { SystemSettings.openStorage(kind) }
        case .turnOff: return .turnOff
        case .waitForUploads:
            status.uploadsSince = clock()
            defaults.set(status.uploadsSince, forKey: Key.uploadsSince)
        case .acknowledgeCode:
            await run { try await $0.acknowledgeCodeChange() }
        case .keepApart(let vault): keepApart(from: vault)
        case .keepQuiet(let id):
            status.quietKept[id] = clock()
            defaults.set(status.quietKept, forKey: Key.quiet)
        case .keepEntities(let ids): await run { for id in ids { try await $0.keep(id) } }
        case .deleteEntities(let ids): await run { for id in ids { try await $0.delete(id) } }
        case .showReturned: return .returned
        }
        return nil
    }

    /// Removes a device, once the owner of this one confirmed it.
    @discardableResult
    func remove(_ id: String) async -> Bool {
        let name = status.devices.first { $0.id == id }?.name ?? status.deviceNames[id] ?? "a device"
        guard await confirmsOwner("Remove “\(name)” from your devices") else { return false }
        return await run { _ = try await $0.remove(id) }
    }

    /// The recovery code that this device has counts, after it was changed on
    /// two at once.
    func keepThisCode() async -> Bool {
        guard let service else { return false }
        do { try await service.giveUpOtherSides() } catch SyncError.notReady {
            problem = "A device in the list still has the other code. Remove it, then try again. If two devices removed each other, use your recovery code instead."
            return false
        } catch {
            problem = text.text(for: error)
            return false
        }
        await sync()
        return true
    }

    /// The person wants this library apart from another one in their iCloud,
    /// or from all of them.
    func keepApart(from vault: String?) {
        if let vault {
            status.apartFrom.insert(vault)
            defaults.set(status.apartFrom.sorted(), forKey: Key.apartFrom)
        } else {
            status.staysApart = true
            defaults.set(true, forKey: Key.apart)
        }
    }

    /// This device is in the library that others have, so nothing is apart.
    private func endApart() {
        status.staysApart = false
        defaults.removeObject(forKey: Key.apart)
    }

    /// Runs one change to the vault, then syncs.
    @discardableResult
    func run(_ work: (any SyncService) async throws -> Void) async -> Bool {
        guard let service else { return false }
        do { try await work(service) } catch {
            if !(error is CancellationError) { problem = text.text(for: error) }
            // Some of it may have been done.
            await sync()
            return false
        }
        await sync()
        return true
    }

    /// Runs a step that puts this device in a library, and shows that only
    /// once the step is through. An app may put ``SyncArrivalView`` in place of
    /// its library as soon as ``isGettingLibrary`` says so. That would take the
    /// step's own sheet away, which stops the step.
    func holdingPhase<Result: Sendable>(_ work: () async throws -> Result) async rethrows -> Result {
        phaseHolds += 1
        defer { phaseHolds -= 1 }
        return try await work()
    }

    /// Call after this device set up, joined or recovered a library.
    func changedVault(joined: Bool) async {
        if let places = await service?.places { places.keep() }
        if joined { endApart() }
        status.report = SyncReport()
        (status.trouble, status.transferTrouble) = (nil, nil)
        if joined {
            do { try await service?.reload() } catch { problem = text.text(for: error) }
        }
        await refresh()
        await sync()
        // The loop may sleep for a minute, and the library is waited for.
        if loop != nil { setActive(true) }
    }

    /// Whether no other device is in the library.
    var isAlone: Bool { !status.devices.contains { !$0.isThisDevice } }

    /// Call after the person turned sync off here.
    func turnedOff(wasAlone: Bool) async {
        transferTask?.cancel()
        endApart()
        status.phase = .off
        status.turnedOff = wasAlone ? .alone : .shared
        defaults.set(status.turnedOff?.rawValue, forKey: Key.turnedOff)
        // It left one just now.
        status.vaultExists = true
        (status.report, status.since) = (SyncReport(), [:])
        defaults.removeObject(forKey: Key.since)
        (status.trouble, status.transferTrouble) = (nil, nil)
        await refresh()
        await sync()
    }

    // MARK: The offer

    /// Whether ``SyncOfferView`` has something to say: there's something to
    /// lose, and it's only here. Not after the person turned sync off.
    public var offersSync: Bool {
        // Read first, so that a view follows it.
        let hidden = offerHiddenUntil
        guard status.phase == .off, status.canSync, status.contents != nil, status.turnedOff == nil, status.vaultExists != true || status.staysApart else { return false }
        return hidden.map { clock() >= $0 } ?? true
    }

    /// Where Turn On Sync leads. Without iCloud, the person chooses the place.
    var turnOnSheet: SyncSheet { status.hasCloud ? .turnOn : .turnOnElsewhere }

    private var offerHiddenUntil: Date? {
        get {
            access(keyPath: \.offerHiddenUntil)
            return (defaults.object(forKey: Key.notNow) as? Date)?.addingTimeInterval(Self.offerPause)
        }
        set {
            withMutation(keyPath: \.offerHiddenUntil) { defaults.set(newValue?.addingTimeInterval(-Self.offerPause), forKey: Key.notNow) }
        }
    }

    func hideOffer() { offerHiddenUntil = clock().addingTimeInterval(Self.offerPause) }

    /// What ``SyncOfferView`` says while nothing more goes up, because few
    /// people look at the page about sync. Not Now hides it there.
    var fullCard: SyncCard? {
        // Read first, so that a view follows it.
        let hidden = fullHiddenAt
        guard isOn, status.isFull, hidden.map({ clock().timeIntervalSince($0) >= Self.fullPause }) ?? true else { return nil }
        return cards.first { $0.id == SyncCards.full }
    }

    private var fullHiddenAt: Date? {
        get {
            access(keyPath: \.fullHiddenAt)
            return defaults.object(forKey: Key.fullNotNow) as? Date
        }
        set { withMutation(keyPath: \.fullHiddenAt) { defaults.set(newValue, forKey: Key.fullNotNow) } }
    }

    func hideFullCard() { fullHiddenAt = clock() }
}

/// What opens over a screen.
enum SyncSheet: Hashable, Identifiable, Sendable {
    case turnOn, turnOnElsewhere, chooseFolder, signIn, turnOff, join, recover, addDevice, settle, recoveryCode, returned
    case device(String)
    var id: Self { self }
}
