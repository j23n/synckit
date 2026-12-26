import Foundation

/// Keeps objects as files in a folder of the person's account with a storage
/// service (docs/FORMAT.md, "The store").
///
/// It keeps a list of the files, so a sync fetches only what changed in it. The
/// list is saved in a folder, encrypted. It's safe to lose: then everything is
/// listed again.
public actor ServiceObjectStore: ObjectStore {
    /// The reason in ``ObjectStoreError/unavailable(_:)`` when the sign-in ended
    /// or the person took the app's access away. It ends only when they sign in
    /// again.
    public static let signedOut = "Sign in again"
    /// The reason when the account has no room left. Nothing more goes up until
    /// the person makes some.
    public static let storageFull = "The storage is full"
    /// The reason when the service doesn't answer. Often there's just no
    /// connection.
    public static let unreachable = "No connection"

    private let service: any StorageService
    private let account: String
    private let saved: SavedListing<ServiceListing>
    private let interval: TimeInterval
    private let clock: @Sendable () -> Date

    private var listing: ServiceListing?
    private var refreshedAt: Date?
    private var savedAt: Date?
    private var refreshing: Task<Void, any Error>?
    private var makingFolder: Task<Void, any Error>?

    /// What was written while the list is being fetched, because an answer may
    /// be from before that.
    private var written: [Write] = []
    private enum Write { case added(String, String), removed(String) }

    /// For how many seconds a changed list isn't saved again.
    private static let savedEvery: TimeInterval = 300

    /// - Parameters:
    ///   - account: the account's ID. A list of another one doesn't count.
    ///   - interval: for how many seconds a list counts as new.
    init(service: any StorageService, account: String, folder: URL, secrets: any SecretStore, interval: TimeInterval = 3, clock: @escaping @Sendable () -> Date = { Date() }) {
        (self.service, self.account, self.interval, self.clock) = (service, account, interval, clock)
        saved = SavedListing(url: folder.appendingPathComponent("service-listing"), secrets: secrets, purpose: "service-listing")
    }

    // MARK: Objects

    public func list(_ prefix: String) async throws -> [String] {
        try await refresh()
        return (listing?.names ?? ServiceListing(account: account).names).filter { $0.hasPrefix(prefix) }
    }

    public func get(_ name: String) async throws -> Data {
        let listing = known()
        do { return try await service.fetch(name, listing.ids(of: name), listing) } catch { throw Self.translate(error, name) }
    }

    public func create(_ name: String, _ data: Data) async throws {
        guard Self.isValidName(name) else { throw ObjectStoreError.unavailable("invalid name \(name)") }
        if known().cursor == nil { try await refresh() }
        guard known().ids(of: name).isEmpty else { throw ObjectStoreError.alreadyExists(name) }
        do {
            try await makeFolder()
            let id: String
            do { id = try await service.save(name, data, known()) } catch ServiceError.notFound {
                // The folder is gone, or it's another one now.
                refreshedAt = nil
                try await refresh()
                try await makeFolder()
                id = try await service.save(name, data, known())
            }
            note(.added(id, name))
        } catch ServiceError.notFound { throw ObjectStoreError.unavailable("The folder changed meanwhile") } catch { throw Self.translate(error, name) }
    }

    public func delete(_ name: String) async throws {
        let listing = known(), ids = listing.ids(of: name)
        do { try await service.delete(name, ids, listing) } catch ServiceError.notFound {} catch { throw Self.translate(error, name) }
        for id in ids { note(.removed(id)) }
    }

    // MARK: The account

    /// How many bytes the account has left. `nil` when it doesn't say.
    public func roomLeft() async throws -> Int64? {
        do { return try await service.roomLeft() } catch { throw Self.translate(error, "") }
    }

    /// Goes on after ``CloudDataCleared``. The next syncs put back what the
    /// vault needs.
    public func startAgain() {
        (listing, refreshedAt, savedAt) = (ServiceListing(account: account), nil, nil)
        saved.remove()
    }

    /// Ends this device's access, when the service can do it for one device
    /// alone. Call it once the store is no longer used.
    func signOut() async { await service.signOut() }

    private static func translate(_ error: any Error, _ name: String) -> any Error {
        switch error {
        case ServiceError.exists: ObjectStoreError.alreadyExists(name)
        case ServiceError.notFound: ObjectStoreError.notFound(name)
        case ServiceError.cleared: CloudDataCleared()
        case ServiceError.signedOut: ObjectStoreError.unavailable(signedOut)
        case ServiceError.full: ObjectStoreError.unavailable(storageFull)
        case ServiceError.unreachable: ObjectStoreError.unavailable(unreachable)
        case ServiceError.unavailable(let reason): ObjectStoreError.unavailable(reason)
        case ServiceError.listExpired: ObjectStoreError.unavailable("The folder changed meanwhile")
        default: error
        }
    }

    // MARK: The list

    private func known() -> ServiceListing {
        if let listing { return listing }
        let read = saved.read().flatMap { $0.account == account ? $0 : nil } ?? ServiceListing(account: account)
        listing = read
        return read
    }

    private func note(_ write: Write) {
        if refreshing != nil { written.append(write) }
        listing.map { listing = Self.apply([write], to: $0) }
    }

    private static func apply(_ writes: [Write], to listing: ServiceListing) -> ServiceListing {
        var listing = listing
        for write in writes {
            switch write {
            case .added(let id, let name): listing.add(id, name)
            case .removed(let id): listing.remove(id)
            }
        }
        return listing
    }

    /// Callers at the same time share one, so that they don't make two.
    private func makeFolder() async throws {
        if let makingFolder { return try await makingFolder.value }
        guard known().folders.isEmpty else { return }
        let task = Task {
            let made = try await service.makeFolder(known())
            listing?.folders = made.folders
        }
        makingFolder = task
        defer { makingFolder = nil }
        try await task.value
    }

    private func isRecent(_ date: Date?, within seconds: TimeInterval) -> Bool {
        date.map { (0..<seconds).contains(clock().timeIntervalSince($0)) } ?? false
    }

    /// Fetches what changed in the list, unless that was just done. Callers at
    /// the same time share one fetch.
    private func refresh() async throws {
        if let refreshing {
            do { return try await refreshing.value } catch { throw Self.translate(error, "") }
        }
        if isRecent(refreshedAt, within: interval) { return }
        let task = Task { try await fetchChanges() }
        refreshing = task
        defer { (refreshing, written) = (nil, []) }
        do { try await task.value } catch { throw Self.translate(error, "") }
        refreshedAt = clock()
    }

    private func fetchChanges() async throws {
        let before = known()
        var next = before, hasMore = true, hasRestarted = false
        while hasMore {
            do { (next, hasMore) = try await service.advance(next, now: clock()) } catch ServiceError.listExpired where !hasRestarted {
                hasRestarted = true
                (next.cursor, next.listedAt) = (nil, nil)
                continue
            }
            // Kept step by step, so a long first list goes on where it stopped.
            next = Self.apply(written, to: next)
            // The folder may have been made meanwhile.
            if next.folders.isEmpty, let made = listing?.folders { next.folders = made }
            listing = next
        }
        if let listing, listing.cursor != before.cursor || listing.folders != before.folders, !isRecent(savedAt, within: Self.savedEvery) {
            saved.write(listing)
            savedAt = clock()
        }
    }
}
