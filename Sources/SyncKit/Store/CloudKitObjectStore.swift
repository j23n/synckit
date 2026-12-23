import Foundation

/// What ``CloudKitObjectStore`` needs from iCloud. Tests have one in memory.
protocol CloudDatabase: Sendable {
    /// Names whoever is signed in. Someone else has other records.
    func account() async throws -> String
    /// The next page of what changed after `token`, or of everything.
    func changes(after token: Data?) async throws -> CloudChanges
    /// Throws ``CloudError/exists`` instead of overwriting.
    func save(_ name: String, _ data: Data) async throws
    func fetch(_ name: String) async throws -> Data
    func delete(_ name: String) async throws
    /// Does nothing when the zone is there.
    func makeZone() async throws
    func subscribe() async throws
}

struct CloudChanges: Sendable {
    var saved: [String]
    var deleted: [String]
    var token: Data
    var hasMore: Bool
}

enum CloudError: Error, Equatable {
    case exists, notFound, noZone
    /// The person deleted the app's data in iCloud's settings.
    case cleared
    case tokenExpired
    case unavailable(String)
}

/// The person deleted the app's data in iCloud's settings, on any device.
/// Nothing is uploaded until the app has asked whether they want to go on with
/// sync, and called ``CloudKitObjectStore/startAgain()``. What's on the devices
/// is still there.
public struct CloudDataCleared: Error, Equatable, Sendable {
    public init() {}
}

/// Keeps objects in the person's private iCloud database, one record each
/// (docs/FORMAT.md, "The store").
///
/// It keeps a list of the names, so a sync fetches only what changed in it. The
/// list is saved in `folder`, encrypted. It's safe to lose: then all names are
/// fetched again.
public actor CloudKitObjectStore: ObjectStore {
    private let database: any CloudDatabase
    private let saved: SavedListing
    private let interval: TimeInterval
    private let clock: @Sendable () -> Date

    private var listing: Listing?
    private var refreshedAt: Date?
    private var refreshing: Task<Void, any Error>?
    /// What was created (`true`) or deleted while the list is being fetched,
    /// because a page may be from before that.
    private var written: [String: Bool] = [:]

    /// - Parameter interval: for how many seconds a list counts as new.
    init(database: any CloudDatabase, folder: URL, secrets: any SecretStore, interval: TimeInterval = 2, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        saved = SavedListing(url: folder.appendingPathComponent("cloud-listing"), secrets: secrets)
        self.interval = interval
        self.clock = clock
    }

    // MARK: Objects

    public func list(_ prefix: String) async throws -> [String] {
        try await refresh()
        return (listing?.names ?? []).filter { $0.hasPrefix(prefix) && Self.isValidName($0) }
    }

    public func get(_ name: String) async throws -> Data {
        do { return try await database.fetch(name) } catch CloudError.noZone { throw ObjectStoreError.notFound(name) } catch { throw Self.translate(error, name) }
    }

    public func create(_ name: String, _ data: Data) async throws {
        guard Self.isValidName(name) else { throw ObjectStoreError.unavailable("invalid name \(name)") }
        do {
            do { try await database.save(name, data) } catch CloudError.noZone {
                // The first object of all, unless the zone was there before.
                refreshedAt = nil
                try await refresh()
                try await database.makeZone()
                try await database.save(name, data)
            }
        } catch { throw Self.translate(error, name) }
        note(name, exists: true)
    }

    public func delete(_ name: String) async throws {
        do { try await database.delete(name) } catch CloudError.notFound {} catch CloudError.noZone {} catch { throw Self.translate(error, name) }
        note(name, exists: false)
    }

    // MARK: iCloud

    /// Has iCloud wake the app with a silent push when another device writes
    /// something. Call it once the app has started.
    public func subscribe() async throws {
        do { try await database.subscribe() } catch { throw Self.translate(error, "") }
    }

    /// Goes on after ``CloudDataCleared``. The next syncs put back what the
    /// vault needs.
    public func startAgain() async throws {
        do { try await database.makeZone() } catch { throw Self.translate(error, "") }
        listing = nil
        refreshedAt = nil
        saved.remove()
    }

    private static func translate(_ error: any Error, _ name: String) -> any Error {
        switch error {
        case CloudError.exists: ObjectStoreError.alreadyExists(name)
        case CloudError.notFound: ObjectStoreError.notFound(name)
        case CloudError.cleared: CloudDataCleared()
        case let CloudError.unavailable(reason): ObjectStoreError.unavailable(reason)
        case CloudError.noZone, CloudError.tokenExpired: ObjectStoreError.unavailable("iCloud changed meanwhile")
        default: error
        }
    }

    // MARK: The list of names

    private func note(_ name: String, exists: Bool) {
        if refreshing != nil { written[name] = exists }
        if exists { listing?.names.insert(name) } else { listing?.names.remove(name) }
    }

    /// Fetches what changed in the list, unless that was just done. Callers at
    /// the same time share one fetch.
    private func refresh() async throws {
        if let refreshing {
            do { return try await refreshing.value } catch { throw Self.translate(error, "") }
        }
        if let refreshedAt, (0..<interval).contains(clock().timeIntervalSince(refreshedAt)) { return }
        let task = Task { try await fetchChanges() }
        refreshing = task
        defer { (refreshing, written) = (nil, [:]) }
        do { try await task.value } catch { throw Self.translate(error, "") }
        refreshedAt = clock()
    }

    private func fetchChanges() async throws {
        refreshedAt = nil
        let account = try await database.account()
        if listing?.account != account {
            listing = saved.read().flatMap { $0.account == account ? $0 : nil } ?? Listing(account: account)
        }
        let before = listing?.token
        var token = before, hasMore = true, hasRestarted = false
        while hasMore {
            let page: CloudChanges
            do { page = try await database.changes(after: token) } catch CloudError.tokenExpired where token != nil && !hasRestarted {
                (token, hasRestarted) = (nil, true)
                listing = Listing(account: account)
                continue
            } catch CloudError.noZone {
                // A zone that was there and is gone was cleared.
                guard token == nil else { throw CloudError.cleared }
                break
            }
            // Kept page by page, so a long first list goes on where it stopped.
            var names = listing?.names ?? []
            names.formUnion(page.saved)
            names.subtract(page.deleted)
            for (name, exists) in written { if exists { names.insert(name) } else { names.remove(name) } }
            (token, hasMore) = (page.token, page.hasMore)
            listing = Listing(account: account, names: names, token: token)
        }
        if let listing, listing.token != before { saved.write(listing) }
    }
}

/// The names in iCloud, up to where a token says.
struct Listing: Codable, Sendable, Equatable {
    var account: String
    var names: Set<String> = []
    var token: Data?
}
