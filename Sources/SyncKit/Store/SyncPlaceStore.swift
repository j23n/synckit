import Foundation

/// The folder that a library syncs through.
public struct SyncFolder: Sendable, Equatable {
    /// What a person calls Apple's folder in iCloud.
    public static let cloudDrive = "iCloud Drive"

    /// The app's own folder, which holds the objects.
    public let url: URL
    /// The folder that the person picked, such as `Music`, or the one around
    /// the app's own when they picked that. Empty for iCloud Drive itself.
    public let picked: String
    /// Where that is, such as `iCloud Drive`. `nil` when there's no name for it.
    public let place: String?
    /// Whether files there say when they have gone up. If not, files stay on
    /// this device, because it could be the only one that has them.
    public let tellsUploads: Bool

    public init(url: URL, picked: String, place: String?, tellsUploads: Bool) {
        (self.url, self.picked, self.place, self.tellsUploads) = (url, picked, place, tellsUploads)
    }

    /// Such as `LocalMusic Sync`.
    public var name: String { url.lastPathComponent }
    public var isInCloudDrive: Bool { place == Self.cloudDrive }
    /// Such as `iCloud Drive › Music`.
    public var location: String { [place, picked].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " › ") }
}

/// Where the library syncs, when the person may choose: iCloud, a folder that
/// they picked, or an account with a storage service. The engine gets this as its store and never notices a
/// change of place, so a place changes only while this device is in no vault.
///
/// A new place is on trial until ``keep()``. ``undo()`` goes back to the one
/// before, also after the app was stopped in between.
public final class SyncPlaceStore: ObjectStore, @unchecked Sendable {
    /// The reason in ``ObjectStoreError/unavailable(_:)`` when the folder was
    /// moved out of reach or deleted, or the app may no longer open it. Only the
    /// person can end it, by picking it again.
    public static let folderGone = "The folder can’t be opened."
    /// The reason when this build can't use iCloud and there's no folder.
    public static let noPlace = "There’s no place to sync yet."

    /// The app's own folder inside the one that the person picks.
    public let folderName: String
    private let cloud: (any ObjectStore)?
    private let reach: any FolderReach
    /// `nil` in an app that offers none.
    public let services: SyncServices?
    private let defaults: UserDefaults
    private let key: String

    /// A place as it's saved. Another `kind` than those known here is from a
    /// newer version.
    private struct Place: Codable, Equatable {
        static let cloud = Place(kind: "cloud")
        /// `cloud`, `folder` or a ``ServiceKind``.
        var kind: String
        var bookmark: Data?
        /// Whether the app's own folder was there. From then on, a missing one
        /// was moved or deleted.
        var isMade: Bool?
        /// For a service: the name of its credentials in the `SecretStore`.
        var credentials: String?

        var service: ServiceKind? { ServiceKind(rawValue: kind) }
    }

    private struct Saved: Codable {
        var place: Place
        /// The one to go back to, while `place` is on trial.
        var before: Place?
    }

    private struct Opened {
        let picked: URL
        let folder: SyncFolder
        let store: FolderObjectStore
    }

    private struct OpenedService {
        let account: ServiceAccount
        let store: ServiceObjectStore
    }

    private let lock = NSRecursiveLock()
    // Only with the lock held.
    private var saved: Saved
    private var opened: Opened?
    private var openedService: OpenedService?
    /// Whether something was written or read since ``settle()`` last found that
    /// all of it is up.
    private var isUnsettled = true

    /// - Parameters:
    ///   - cloud: the store in iCloud, which is the place until the person
    ///     chooses another. `nil` in a build that can't use iCloud.
    ///   - folderName: the app's own folder in the one that the person picks or
    ///     in their account, such as `LocalMusic Sync`. It's the same on every
    ///     device, so never change it.
    ///   - services: the storage services that the person may choose.
    ///   - defaults: keeps which place it is.
    public init(cloud: (any ObjectStore)?, folderName: String, reach: any FolderReach, services: SyncServices? = nil, defaults: UserDefaults, key: String = "SyncKit.place") {
        (self.cloud, self.folderName, self.reach, self.services, self.defaults, self.key) = (cloud, folderName, reach, services, defaults, key)
        saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved(place: .cloud)
    }

    // MARK: Which place

    /// Whether this build can use iCloud.
    public var hasCloud: Bool { cloud != nil }

    /// Whether this build has a place now.
    public var hasStore: Bool { lock.withLock { cloud != nil || saved.place.kind != Place.cloud.kind } }

    /// Whether the place is iCloud.
    public var isCloud: Bool { lock.withLock { saved.place == .cloud } }

    /// Whether the place is a folder, even one that can't be opened now.
    public var isFolder: Bool { lock.withLock { saved.place.kind == "folder" } }

    /// The folder, or `nil` in iCloud and while it can't be opened.
    public var folder: SyncFolder? { lock.withLock { isFolder ? try? open().folder : nil } }

    /// Which service the place is with, even one that the person has to sign in
    /// to again. `nil` for iCloud and a folder.
    public var serviceKind: ServiceKind? { lock.withLock { saved.place.service } }

    /// The account with that service. `nil` for iCloud and a folder, and while
    /// it can't be read from the Keychain.
    public var account: ServiceAccount? { lock.withLock { serviceKind == nil ? nil : try? openService().account } }

    /// Whether the place is on trial.
    public var isOnTrial: Bool { lock.withLock { saved.before != nil } }

    /// Tries a folder that the person picked: the one that holds the app's own,
    /// or that one itself. It writes nothing there.
    @discardableResult
    public func tryFolder(_ folder: URL) throws -> SyncFolder {
        let place = Place(kind: "folder", bookmark: try reach.bookmark(folder))
        return try lock.withLock {
            // Before anything changes, so that nothing has to go back.
            let new = try open(place)
            change(to: new.place, new.opened)
            return new.opened.folder
        }
    }

    /// Tries iCloud, such as for a new library after one in a folder.
    public func tryCloud() { lock.withLock { if saved.place != .cloud { change(to: .cloud, nil) } } }

    /// Tries an account that the person just signed in to. It writes nothing
    /// there.
    @discardableResult
    public func tryService(_ service: SignedInService) throws -> ServiceAccount {
        try lock.withLock {
            let new = try open(service)
            change(to: new.place, nil)
            openedService = new.opened
            return new.opened.account
        }
    }

    private func change(to place: Place, _ new: Opened?) {
        // Another one was on trial, and nobody goes back to that.
        if saved.before != nil { forget(saved.place) }
        close()
        opened = new
        isUnsettled = true
        saved = Saved(place: place, before: saved.before ?? saved.place)
        save()
    }

    /// Makes the app's own folder, before this device starts a library in it.
    public func makeFolder() throws {
        try lock.withLock {
            guard isFolder, saved.place.isMade != true else { return }
            try FileManager.default.createDirectory(at: open().folder.url, withIntermediateDirectories: true)
            saved.place.isMade = true
            save()
        }
    }

    /// This device is in a library there. From then on, a folder that's missing
    /// counts as out of reach and not as empty.
    public func keep() {
        lock.withLock {
            guard let before = saved.before else { return }
            saved.before = nil
            if isFolder { saved.place.isMade = true }
            save()
            forget(before)
        }
    }

    /// Goes back to the place before the trial.
    public func undo() {
        lock.withLock {
            guard let before = saved.before else { return }
            let tried = saved.place
            close()
            isUnsettled = true
            saved = Saved(place: before)
            save()
            forget(tried)
        }
    }

    /// Goes on with a folder that the person picked again, such as after they
    /// moved it, if `isRight` says that it has the same library. Otherwise
    /// nothing changes.
    public func replaceFolder(with folder: URL, if isRight: @Sendable (any ObjectStore) async throws -> Bool) async throws -> Bool {
        var (place, new) = try open(Place(kind: "folder", bookmark: reach.bookmark(folder)))
        do {
            guard try await isRight(new.store) else {
                reach.close(new.picked)
                return false
            }
        } catch {
            reach.close(new.picked)
            throw error
        }
        place.isMade = true
        lock.withLock {
            close()
            opened = new
            isUnsettled = true
            saved.place = place
            save()
        }
        return true
    }

    /// Goes on with an account that the person signed in to again, after the old
    /// sign-in ended or their server moved. Another account than before counts
    /// only if `isRight` says that it has the same library. Otherwise nothing
    /// changes.
    public func replaceService(with service: SignedInService, if isRight: @Sendable (any ObjectStore) async throws -> Bool) async throws -> Bool {
        guard let old = lock.withLock({ saved.place.service == nil ? nil : saved.place }) else { return false }
        let isSame = account == service.account, new = try open(service)
        do {
            var isRightOne = isSame
            if !isRightOne { isRightOne = try await isRight(new.opened.store) }
            guard isRightOne else {
                forget(new.place)
                return false
            }
        } catch {
            forget(new.place)
            throw error
        }
        lock.withLock {
            close()
            openedService = new.opened
            saved.place = new.place
            save()
            forget(old)
        }
        return true
    }

    private func save() { defaults.set(try? JSONEncoder().encode(saved), forKey: key) }

    private func close() {
        if let opened { reach.close(opened.picked) }
        (opened, openedService) = (nil, nil)
    }

    // MARK: The account

    private func open(_ service: SignedInService) throws -> (place: Place, opened: OpenedService) {
        guard let services else { throw ObjectStoreError.unavailable(Self.noPlace) }
        let account = service.account, key = "service-" + UUID().uuidString.lowercased()
        try services.secrets.write(key, Wire.encode(service.credentials))
        let store = services.store(account.kind, key: key, account: account.id, folderName: folderName)
        return (Place(kind: account.kind.rawValue, credentials: key), OpenedService(account: account, store: store))
    }

    private func openService() throws -> OpenedService {
        if let openedService { return openedService }
        guard let services, let kind = saved.place.service, let key = saved.place.credentials else { throw ObjectStoreError.unavailable(Self.noPlace) }
        // Throws the Keychain's error while it's locked.
        guard let data = try services.secrets.read(key), let credentials = try? Wire.decode(ServiceCredentials.self, from: data) else {
            throw ObjectStoreError.unavailable(ServiceObjectStore.signedOut)
        }
        let new = OpenedService(account: credentials.account, store: services.store(kind, key: key, account: credentials.accountID, folderName: folderName))
        openedService = new
        return new
    }

    /// Drops the credentials of an account that's no longer the place. Nextcloud
    /// deletes this device's password too.
    private func forget(_ place: Place) {
        guard let services, let kind = place.service, let key = place.credentials else { return }
        // It reads them before they're gone.
        let store = services.store(kind, key: key, account: "", folderName: folderName)
        Task {
            await store.signOut()
            try? services.secrets.remove(key)
        }
    }

    /// Goes on after ``CloudDataCleared``, when the place is an account. The
    /// next syncs put back what the vault needs.
    public func startAgain() async throws { try await lock.withLock { try openService() }.store.startAgain() }

    /// How many bytes the account has left. `nil` when it doesn't say, and for
    /// iCloud and a folder.
    public func roomLeft() async throws -> Int64? {
        guard serviceKind != nil else { return nil }
        return try await lock.withLock { try openService() }.store.roomLeft()
    }

    // MARK: The folder

    private func open(_ place: Place) throws -> (place: Place, opened: Opened) {
        guard place.kind == "folder", let bookmark = place.bookmark else { throw ObjectStoreError.unavailable(Self.noPlace) }
        guard let (picked, renewed) = try? reach.open(bookmark) else { throw ObjectStoreError.unavailable(Self.folderGone) }
        var place = place
        if let renewed { place.bookmark = renewed }
        // The app's own folder counts, too.
        let isOwn = picked.lastPathComponent == folderName
        let url = isOwn ? picked : picked.appendingPathComponent(folderName, isDirectory: true)
        let around = isOwn ? picked.deletingLastPathComponent() : picked, name = reach.place(of: picked)
        let isTop = around.lastPathComponent == "com~apple~CloudDocs"
        let folder = SyncFolder(url: url, picked: isTop ? "" : around.lastPathComponent, place: name, tellsUploads: reach.tellsUploads(picked))
        return (place, Opened(picked: picked, folder: folder, store: FolderObjectStore(folder: url, files: reach.files(inside: picked))))
    }

    /// The folder in use, found again when it was moved.
    private func open() throws -> Opened {
        if let opened, isThere(opened) { return opened }
        close()
        let new = try open(saved.place)
        guard isThere(new.opened) else {
            reach.close(new.opened.picked)
            throw ObjectStoreError.unavailable(Self.folderGone)
        }
        opened = new.opened
        if new.place != saved.place {
            saved.place = new.place
            save()
        }
        return new.opened
    }

    private func isThere(_ opened: Opened) -> Bool {
        FileManager.default.fileExists(atPath: (saved.place.isMade == true ? opened.folder.url : opened.picked).path)
    }

    // MARK: Its objects

    private func current(touches: Bool = false) throws -> any ObjectStore {
        try lock.withLock {
            if touches { isUnsettled = true }
            if saved.place.service != nil { return try openService().store }
            if saved.place.kind != Place.cloud.kind { return try open().store }
            guard let cloud else { throw ObjectStoreError.unavailable(Self.noPlace) }
            return cloud
        }
    }

    public func list(_ prefix: String) async throws -> [String] { try await current().list(prefix) }
    public func get(_ name: String) async throws -> Data { try await current(touches: name.hasPrefix("blob/")).get(name) }
    public func create(_ name: String, _ data: Data) async throws { try await current(touches: true).create(name, data) }
    public func create(_ objects: [NewObject]) async -> [Result<Void, any Error>] {
        do { return try await current(touches: true).create(objects) } catch { return objects.map { _ in .failure(error) } }
    }
    public func batchLimit() async throws -> BatchLimit { try await current().batchLimit() }
    public func delete(_ name: String) async throws { try await current().delete(name) }
    public func isStored(_ name: String) async throws -> Bool { try await current().isStored(name) }
    public func isConfirmed(_ name: String) async throws -> Bool { try await current().isConfirmed(name) }

    /// What a folder hasn't sent on yet, and frees the room of what it has
    /// (``FolderObjectStore/settle()``). Nothing in iCloud or an account. It looks only when
    /// something may have changed, so call it after each sync.
    public func settle() async throws -> SyncUploads {
        guard let folder = try lock.withLock({ () -> FolderObjectStore? in
            guard isFolder, isUnsettled else { return nil }
            isUnsettled = false
            return try open().store
        }) else { return SyncUploads() }
        do {
            let names = try await folder.settle()
            if !names.isEmpty { lock.withLock { isUnsettled = true } }
            // blob/<vault>/<writer>/<ID>/<number>
            let files = Set(names.filter { $0.hasPrefix("blob/") }.map { $0.split(separator: "/").dropLast().joined(separator: "/") })
            return SyncUploads(files: files.count, objects: names.count)
        } catch {
            lock.withLock { isUnsettled = true }
            throw error
        }
    }
}

/// What this device has written into a folder and hasn't gone up from there.
public struct SyncUploads: Sendable, Equatable {
    /// How many blobs.
    public var files: Int
    /// How many objects in all, edits among them.
    public var objects: Int

    public init(files: Int = 0, objects: Int = 0) { (self.files, self.objects) = (files, objects) }
}
