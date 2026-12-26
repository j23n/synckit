import Foundation

public enum ObjectStoreError: Error, Equatable, Sendable {
    case alreadyExists(String)
    case notFound(String)
    /// No connection, or no iCloud account. Worth trying again later.
    case unavailable(String)
}

/// Where sealed objects live (docs/FORMAT.md, "The store"). Objects are
/// created, read, listed and deleted, but never changed.
public protocol ObjectStore: Sendable {
    /// Names starting with `prefix`, in no particular order.
    func list(_ prefix: String) async throws -> [String]
    func get(_ name: String) async throws -> Data
    /// Throws `alreadyExists` when it can tell that the name exists. A store
    /// that can't tell (iCloud Drive) may let two writers race; the format
    /// allows for it.
    func create(_ name: String, _ data: Data) async throws
    /// Creates several objects at once, and returns for each, in the same
    /// order, what ``create(_:_:)`` would have. One that fails holds up no
    /// other. Without its own answer, one after another until the store can't
    /// be reached.
    func create(_ objects: [NewObject]) async -> [Result<Void, any Error>]
    /// How much fits into one call of ``create(_:)-([NewObject])``. Without its
    /// own answer, one object. A store that wraps another one passes both on.
    func batchLimit() async throws -> BatchLimit
    /// Does nothing when the object is already gone.
    func delete(_ name: String) async throws
    /// Whether an object is safe with the store, so that it outlives this
    /// device. A store that keeps a copy here first and uploads it later, as
    /// iCloud Drive does, returns `false` until it's up: until then nothing
    /// that the object replaces is deleted. Without its own answer, a store
    /// counts as one whose ``create(_:_:)`` returns once the object is up. It
    /// isn't asked about an object that the store doesn't list.
    func isStored(_ name: String) async throws -> Bool
    /// Whether the store knows for certain that an object is safe with it.
    /// Only then may a device drop its own copy of a file. A folder that can't
    /// tell what has gone up returns `true` from ``isStored(_:)`` once the
    /// object is written, so that nothing waits forever, but `false` here.
    /// Without its own answer, the same as ``isStored(_:)``. A store that wraps
    /// another one passes both on.
    func isConfirmed(_ name: String) async throws -> Bool
}

/// An object that is to go into a store.
public struct NewObject: Sendable, Equatable {
    public var name: String
    public var data: Data

    public init(_ name: String, _ data: Data) { (self.name, self.data) = (name, data) }
}

/// How many objects a store takes at once, and how many bytes in all. One
/// object alone may be larger. A store far away takes about as long for one
/// small object as for many together.
public struct BatchLimit: Sendable, Equatable {
    public var count: Int
    public var bytes: Int

    public init(count: Int, bytes: Int) { (self.count, self.bytes) = (count, bytes) }

    public static let one = BatchLimit(count: 1, bytes: 0)
}

extension ObjectStore {
    public func batchLimit() async throws -> BatchLimit { .one }

    public func create(_ objects: [NewObject]) async -> [Result<Void, any Error>] {
        var results: [Result<Void, any Error>] = [], stop: (any Error)?
        for object in objects {
            if let stop {
                results.append(.failure(stop))
                continue
            }
            do {
                try await create(object.name, object.data)
                results.append(.success(()))
            } catch {
                results.append(.failure(error))
                if case ObjectStoreError.alreadyExists = error { continue }
                stop = error
            }
        }
        return results
    }

    public func isStored(_ name: String) async throws -> Bool { true }
    public func isConfirmed(_ name: String) async throws -> Bool { try await isStored(name) }

    /// Whether `name` is a valid object name: lowercase letters, digits, `-`
    /// and `/`, never `.`. Anything else (iCloud Drive's conflict copies, a
    /// file someone put there) is ignored.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("/") && !name.hasSuffix("/") && !name.contains("//")
            && name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "/" }
    }
}

/// How ``FolderObjectStore`` reaches its folder. The default is the local
/// file system. An app whose folder is in iCloud Drive passes a
/// ``CoordinatedFolderAccess``, which coordinates reads and writes and
/// downloads files first.
public protocol FolderAccess: Sendable {
    /// The paths of every file under `folder`, relative to it, with `/`.
    /// Empty for a folder that nobody has made yet. Throws when it can't tell,
    /// such as for a picked folder that can't be reached, and never returns
    /// an empty list then: a store that shows nothing looks like one that
    /// lost everything.
    func listFiles(in folder: URL) async throws -> [String]
    func fileExists(at url: URL) async -> Bool
    func readData(at url: URL) async throws -> Data
    /// Writes a new file so that nobody sees half of it: elsewhere on the
    /// volume first, then moved or linked into place. Returns false when a
    /// file is already there.
    func createFile(at url: URL, with data: Data) async throws -> Bool
    /// Deletes a file, if it's there, and the folders it was in that are
    /// empty now, up to `folder`, which stays.
    func removeFile(at url: URL, in folder: URL) async throws
    /// Whether a file is safe outside this device. In iCloud Drive that's
    /// `ubiquitousItemIsUploadedKey`. `true` for a folder that can't tell.
    /// Without its own answer, `true`.
    func isUploaded(at url: URL) async throws -> Bool
    /// The same, but `false` for a folder that can't tell. Without its own
    /// answer, the same as ``isUploaded(at:)``.
    func isConfirmed(at url: URL) async throws -> Bool
    /// Drops the copy on this device of a file that is safe elsewhere, and
    /// that comes down again when it's read. Does nothing without its own
    /// answer.
    func dropCopy(of url: URL) async throws
}

extension FolderAccess {
    public func isUploaded(at url: URL) async throws -> Bool { true }
    public func isConfirmed(at url: URL) async throws -> Bool { try await isUploaded(at: url) }
    public func dropCopy(of url: URL) async throws {}
}

/// The local file system, for tests and for trying sync on one Mac. It
/// can't tell a folder that it can't reach from one that nobody has made, so
/// a folder that may be out of reach needs a ``CoordinatedFolderAccess``.
public struct LocalFolderAccess: FolderAccess {
    public init() {}

    public func listFiles(in folder: URL) throws -> [String] {
        // The enumerator doesn't follow a link to the folder itself.
        guard let enumerator = FileManager.default.enumerator(atPath: folder.resolvingSymlinksInPath().path) else { return [] }
        var result: [String] = []
        while let path = enumerator.nextObject() as? String {
            if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeRegular { result.append(path) }
        }
        return result
    }

    public func fileExists(at url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    public func readData(at url: URL) throws -> Data { try Data(contentsOf: url) }

    public func createFile(at url: URL, with data: Data) throws -> Bool {
        let parent = url.deletingLastPathComponent(), temporary = parent.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var attempts = 0
        while true {
            attempts += 1
            do {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                try data.write(to: temporary)
                // Whoever sent it forgets it now, so it must survive a power cut.
                try syncToDisk(temporary)
                // A hard link fails when the name exists, so two writers can't
                // both create it.
                try FileManager.default.linkItem(at: temporary, to: url)
                try? syncToDisk(parent)
                return true
            } catch {
                if fileExists(at: url) { return false }
                // Another device may delete the folder at any of these steps,
                // because it was empty. A Mac then sometimes doesn't find a
                // file that was just written.
                guard attempts < 20 else { throw error }
            }
        }
    }

    public func removeFile(at url: URL, in folder: URL) throws {
        if fileExists(at: url) { try FileManager.default.removeItem(at: url) }
        var parent = url.deletingLastPathComponent()
        // `rmdir` leaves a folder that isn't empty.
        while parent.path.count > folder.path.count, parent.path.hasPrefix(folder.path + "/"), rmdir(parent.path) == 0 { parent.deleteLastPathComponent() }
    }
}

/// Keeps objects as files in a folder: a folder in the app's iCloud
/// container outside `Documents/`, or a local folder.
///
/// An object named `log/<device>/3/<random>` is that file in the folder.
public struct FolderObjectStore: ObjectStore {
    public let folder: URL
    private let files: any FolderAccess

    public init(folder: URL, files: any FolderAccess = LocalFolderAccess()) {
        self.folder = folder
        self.files = files
    }

    private func url(_ name: String) -> URL { folder.appendingPathComponent(name, isDirectory: false) }

    public func list(_ prefix: String) async throws -> [String] {
        // Look only inside the prefix's own folder, so listing logs doesn't
        // walk through every blob.
        let parent = prefix.split(separator: "/", omittingEmptySubsequences: false).dropLast().joined(separator: "/")
        let base = parent.isEmpty ? "" : parent + "/"
        do {
            return try await files.listFiles(in: parent.isEmpty ? folder : folder.appendingPathComponent(parent, isDirectory: true))
                .map { base + $0 }.filter { $0.hasPrefix(prefix) && Self.isValidName($0) }
        } catch {
            throw ObjectStoreError.unavailable(error.localizedDescription)
        }
    }

    public func get(_ name: String) async throws -> Data {
        guard await files.fileExists(at: url(name)) else { throw ObjectStoreError.notFound(name) }
        do { return try await files.readData(at: url(name)) } catch {
            if await !files.fileExists(at: url(name)) { throw ObjectStoreError.notFound(name) }
            throw ObjectStoreError.unavailable(error.localizedDescription)
        }
    }

    public func create(_ name: String, _ data: Data) async throws {
        guard Self.isValidName(name) else { throw ObjectStoreError.unavailable("invalid name \(name)") }
        let created: Bool
        do { created = try await files.createFile(at: url(name), with: data) } catch {
            throw ObjectStoreError.unavailable(error.localizedDescription)
        }
        guard created else { throw ObjectStoreError.alreadyExists(name) }
    }

    public func delete(_ name: String) async throws {
        do { try await files.removeFile(at: url(name), in: folder) } catch {
            throw ObjectStoreError.unavailable(error.localizedDescription)
        }
    }

    public func isStored(_ name: String) async throws -> Bool {
        do { return try await files.isUploaded(at: url(name)) } catch { throw ObjectStoreError.unavailable(error.localizedDescription) }
    }

    public func isConfirmed(_ name: String) async throws -> Bool {
        do { return try await files.isConfirmed(at: url(name)) } catch { throw ObjectStoreError.unavailable(error.localizedDescription) }
    }

    /// Looks through the whole folder: returns the names of the objects that
    /// haven't gone up yet, and drops the folder's copies of blobs that have.
    /// The engine keeps its own copy of a blob, so the folder's would take the
    /// same room again. Call it now and then, and not while nothing was written
    /// or read, because it asks about every object.
    @discardableResult
    public func settle() async throws -> [String] {
        var waiting: [String] = []
        for name in try await list("") {
            try Task.checkCancellation()
            if try await !isStored(name) {
                // It may have been deleted meanwhile.
                if await files.fileExists(at: url(name)) { waiting.append(name) }
            } else if name.hasPrefix("blob/"), try await isConfirmed(name) {
                // One that's in use stays until the next time.
                try? await files.dropCopy(of: url(name))
            }
        }
        return waiting
    }
}

/// The objects of one vault (docs/FORMAT.md, "Objects in the store"). The
/// vault's ID comes after the first part of a name, so `keys/1/<ID>` is stored
/// as `keys/<vault>/1/<ID>`, and finding the vaults lists only keyrings. The
/// names inside, without the vault ID, are the ones that are sealed and signed.
struct VaultStore: ObjectStore {
    let base: any ObjectStore
    let vault: String

    private func stored(_ name: String) -> String {
        guard let slash = name.firstIndex(of: "/") else { return name + "/" + vault }
        return name[..<slash] + "/" + vault + name[slash...]
    }

    func list(_ prefix: String) async throws -> [String] {
        let kind = prefix.prefix { $0 != "/" }
        return try await base.list(stored(prefix)).map { String(kind + $0.dropFirst(kind.count + 1 + vault.count)) }
    }

    func get(_ name: String) async throws -> Data { try await base.get(stored(name)) }
    func create(_ name: String, _ data: Data) async throws { try await base.create(stored(name), data) }
    func create(_ objects: [NewObject]) async -> [Result<Void, any Error>] { await base.create(objects.map { NewObject(stored($0.name), $0.data) }) }
    func batchLimit() async throws -> BatchLimit { try await base.batchLimit() }
    func delete(_ name: String) async throws { try await base.delete(stored(name)) }
    func isStored(_ name: String) async throws -> Bool { try await base.isStored(stored(name)) }
    func isConfirmed(_ name: String) async throws -> Bool { try await base.isConfirmed(stored(name)) }
}
