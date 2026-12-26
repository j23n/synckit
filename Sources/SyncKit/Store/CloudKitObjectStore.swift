import Foundation

/// What ``CloudKitObjectStore`` needs from iCloud. Tests have one in memory.
protocol CloudDatabase: Sendable {
    /// Names whoever is signed in. Someone else has other records.
    func account() async throws -> String
    /// The next page of what changed after `token`, or of everything.
    func changes(after token: Data?) async throws -> CloudChanges
    /// Saves the objects in one request. Returns what went wrong for each, in
    /// the same order: ``CloudError/exists`` instead of overwriting.
    func save(_ objects: [NewObject]) async throws -> [(any Error)?]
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
    /// Not the account that the list is of.
    case otherAccount
    case tokenExpired
    /// A request with too much in it.
    case tooLarge
    /// iCloud asks to wait for this many seconds.
    case busy(TimeInterval)
    case unavailable(String)
}

/// The person deleted the app's data in iCloud's settings, on any device.
/// Nothing is uploaded until the app has asked whether they want to go on with
/// sync, and called ``CloudKitObjectStore/startAgain()``. What's on the devices
/// is still there.
public struct CloudDataCleared: Error, Equatable, Sendable {
    public init() {}
}

/// Another iCloud account is signed in than the one that the store was used
/// with. Nothing goes into it until the app has asked whether the library
/// should move there, and called ``CloudKitObjectStore/startAgain()``, or until
/// the old account is back.
public struct CloudAccountChanged: Error, Equatable, Sendable {
    public init() {}
}

/// Keeps objects in the person's private iCloud database, one record each
/// (docs/FORMAT.md, "The store").
///
/// It keeps a list of the names, so a sync fetches only what changed in it. The
/// list is saved in `folder`, encrypted. It's safe to lose: then all names are
/// fetched again.
public actor CloudKitObjectStore: ObjectStore {
    /// The reason in ``ObjectStoreError/unavailable(_:)`` when nobody is signed
    /// in to iCloud. It ends only when the person signs in.
    public static let signedOut = "Sign in to iCloud on this device"
    /// The reason when the person's iCloud has no room left. Nothing more goes
    /// up until they make some.
    public static let storageFull = "Your iCloud storage is full"

    private let database: any CloudDatabase
    private let saved: SavedListing<Listing>
    private let interval: TimeInterval
    private let clock: @Sendable () -> Date

    private var listing: Listing?
    private var refreshedAt: Date?
    private var savedAt: Date?
    private var checkedAt: Date?
    private var refreshing: Task<Void, any Error>?
    /// What was created (`true`) or deleted while the list is being fetched,
    /// because a page may be from before that.
    private var written: [String: Bool] = [:]

    /// A record holds up to 1 MB. Anything over this goes in an asset.
    static let inlineLimit = 200_000
    /// What the records of one request hold without their assets. iCloud takes
    /// 2 MB.
    static let requestLimit = 1_500_000
    /// iCloud takes 200 assets in a request, and may want more than one of its
    /// tokens for each.
    private static let limit = BatchLimit(count: 100, bytes: 9_000_000)
    /// For how many seconds in all files wait when iCloud is busy.
    private static let patience: TimeInterval = 120

    /// For how many seconds a changed list isn't saved again.
    private static let savedEvery: TimeInterval = 300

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
        do {
            try await checkAccount()
            return try await database.fetch(name)
        } catch CloudError.noZone { throw ObjectStoreError.notFound(name) } catch { throw Self.translate(error, name) }
    }

    public func create(_ name: String, _ data: Data) async throws {
        for result in await create([NewObject(name, data)], patience: 10) { try result.get() }
    }

    public func batchLimit() -> BatchLimit { Self.limit }

    public func create(_ objects: [NewObject]) async -> [Result<Void, any Error>] { await create(objects, patience: Self.patience) }

    private func create(_ objects: [NewObject], patience: TimeInterval) async -> [Result<Void, any Error>] {
        var results = objects.map { object -> Result<Void, any Error>? in
            Self.isValidName(object.name) ? nil : .failure(ObjectStoreError.unavailable("invalid name \(object.name)"))
        }
        await withTaskGroup(of: [(Int, (any Error)?)].self) { group in
            for request in Self.requests(for: objects.indices.filter { results[$0] == nil }, of: objects) {
                group.addTask { await zip(request, self.save(request.map { objects[$0] }, patience: patience)).map { ($0, $1) } }
            }
            for await saved in group {
                for (index, error) in saved {
                    let name = objects[index].name
                    if error == nil { note(name, exists: true) }
                    results[index] = error.map { .failure(Self.translate($0, name)) } ?? .success(())
                }
            }
        }
        return results.map { $0 ?? .failure(CancellationError()) }
    }

    /// Splits objects into requests that iCloud takes: those that fit into
    /// their records apart from those that need an asset.
    static func requests(for indices: [Int], of objects: [NewObject]) -> [[Int]] {
        let large = indices.filter { objects[$0].data.count > inlineLimit }
        var result = large.isEmpty ? [] : [large], small: [Int] = [], bytes = 0
        for index in indices where objects[index].data.count <= inlineLimit {
            let size = objects[index].data.count
            if bytes + size > requestLimit {
                result.append(small)
                (small, bytes) = ([], 0)
            }
            small.append(index)
            bytes += size
        }
        return small.isEmpty ? result : result + [small]
    }

    /// Returns what went wrong for each. Waits while iCloud is busy, if that
    /// isn't for long, and halves what is too much for one request.
    private func save(_ objects: [NewObject], patience: TimeInterval) async -> [(any Error)?] {
        var errors = [(any Error)?](repeating: nil, count: objects.count), left = Array(objects.indices), waited: TimeInterval = 0, madeZone = false
        while !left.isEmpty {
            do {
                try await checkAccount()
                for (index, error) in zip(left, try await database.save(left.map { objects[$0] })) { errors[index] = error }
            } catch CloudError.tooLarge where left.count > 1 {
                let half = left.count / 2
                for part in [left.prefix(half), left.dropFirst(half)] {
                    for (index, error) in zip(part, await save(part.map { objects[$0] }, patience: patience)) { errors[index] = error }
                }
                return errors
            } catch { for index in left { errors[index] = error } }
            do {
                let zoneless = left.filter { errors[$0] as? CloudError == .noZone }
                if !zoneless.isEmpty, !madeZone {
                    // The first object of all, unless the zone was there before.
                    madeZone = true
                    refreshedAt = nil
                    try await refresh()
                    try await database.makeZone()
                    left = zoneless
                    continue
                }
                var wait: TimeInterval = 0
                left = left.filter { index in
                    guard case CloudError.busy(let seconds)? = errors[index] else { return false }
                    wait = max(wait, seconds)
                    return true
                }
                waited += max(wait, 1)
                guard !left.isEmpty, waited <= patience else { return errors }
                try await Task.sleep(for: .seconds(wait))
            } catch {
                for index in left { errors[index] = error }
                return errors
            }
        }
        return errors
    }

    public func delete(_ name: String) async throws {
        do {
            try await checkAccount()
            try await database.delete(name)
        } catch CloudError.notFound {} catch CloudError.noZone {} catch { throw Self.translate(error, name) }
        note(name, exists: false)
    }

    // MARK: iCloud

    /// Has iCloud wake the app with a silent push when another device writes
    /// something. Call it once the app has started.
    public func subscribe() async throws {
        do { try await database.subscribe() } catch { throw Self.translate(error, "") }
    }

    /// Goes on after ``CloudDataCleared``, or with the new account after
    /// ``CloudAccountChanged``. The next syncs put back what the vault needs.
    public func startAgain() async throws {
        do { try await database.makeZone() } catch { throw Self.translate(error, "") }
        (listing, refreshedAt, savedAt, checkedAt) = (nil, nil, nil, nil)
        saved.remove()
    }

    private static func translate(_ error: any Error, _ name: String) -> any Error {
        switch error {
        case CloudError.exists: ObjectStoreError.alreadyExists(name)
        case CloudError.notFound: ObjectStoreError.notFound(name)
        case CloudError.cleared: CloudDataCleared()
        case CloudError.otherAccount: CloudAccountChanged()
        case CloudError.busy: ObjectStoreError.unavailable("iCloud is busy")
        case CloudError.tooLarge: ObjectStoreError.unavailable("Too much for iCloud at once")
        case let CloudError.unavailable(reason): ObjectStoreError.unavailable(reason)
        case CloudError.noZone, CloudError.tokenExpired: ObjectStoreError.unavailable("iCloud changed meanwhile")
        default: error
        }
    }

    /// The account's name. Throws when it isn't the one that the list is of, so
    /// that nothing is mixed into what someone else has in their iCloud.
    @discardableResult
    private func checkAccount() async throws -> String {
        if let account = listing?.account, isRecent(checkedAt, within: interval) { return account }
        let account = try await database.account()
        if listing == nil { listing = saved.read() ?? Listing(account: account) }
        guard listing?.account == account else { throw CloudError.otherAccount }
        checkedAt = clock()
        return account
    }

    private func isRecent(_ date: Date?, within seconds: TimeInterval) -> Bool {
        date.map { (0..<seconds).contains(clock().timeIntervalSince($0)) } ?? false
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
        if isRecent(refreshedAt, within: interval) { return }
        let task = Task { try await fetchChanges() }
        refreshing = task
        defer { (refreshing, written) = (nil, [:]) }
        do { try await task.value } catch { throw Self.translate(error, "") }
        refreshedAt = clock()
    }

    private func fetchChanges() async throws {
        (refreshedAt, checkedAt) = (nil, nil)
        let account = try await checkAccount()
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
        // While much goes up, the list changes all the time, and it can be long.
        // An old one with its token is as good.
        if let listing, listing.token != before, !isRecent(savedAt, within: Self.savedEvery) {
            saved.write(listing)
            savedAt = clock()
        }
    }
}

/// The names in iCloud, up to where a token says.
struct Listing: Codable, Sendable, Equatable {
    var account: String
    var names: Set<String> = []
    var token: Data?
}
