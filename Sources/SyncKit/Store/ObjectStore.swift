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
    /// Does nothing when the object is already gone.
    func delete(_ name: String) async throws
}

extension ObjectStore {
    /// Whether `name` is a valid object name: lowercase letters, digits, `-`
    /// and `/`, never `.`. Anything else (iCloud Drive's conflict copies, a
    /// file someone put there) is ignored.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("/") && !name.hasSuffix("/") && !name.contains("//")
            && name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "/" }
    }
}

/// How ``FolderObjectStore`` reaches its folder. The default is the local
/// file system. An app whose folder is in iCloud Drive passes an access that
/// coordinates reads and writes and downloads files first.
public protocol FolderAccess: Sendable {
    /// The paths of every file under `folder`, relative to it, with `/`.
    func listFiles(in folder: URL) throws -> [String]
    func fileExists(at url: URL) -> Bool
    func readData(at url: URL) throws -> Data
    /// Writes a new file atomically: beside its name, then moved into place.
    /// Returns false when a file is already there.
    func createFile(at url: URL, with data: Data) throws -> Bool
    func removeItem(at url: URL) throws
}

/// The local file system, for tests and for trying sync on one Mac.
public struct LocalFolderAccess: FolderAccess {
    public init() {}

    public func listFiles(in folder: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        let base = folder.standardizedFileURL.path + "/"
        var result: [String] = []
        for case let url as URL in enumerator where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            let path = url.standardizedFileURL.path
            if path.hasPrefix(base) { result.append(String(path.dropFirst(base.count))) }
        }
        return result
    }

    public func fileExists(at url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    public func readData(at url: URL) throws -> Data { try Data(contentsOf: url) }

    public func createFile(at url: URL, with data: Data) throws -> Bool {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        // Whoever sent it forgets it now, so it must survive a power cut.
        try syncToDisk(temporary)
        do {
            // A hard link fails when the name exists, so two writers can't
            // both create it.
            try FileManager.default.linkItem(at: temporary, to: url)
            return true
        } catch {
            if fileExists(at: url) { return false }
            throw error
        }
    }

    public func removeItem(at url: URL) throws {
        guard fileExists(at: url) else { return }
        try FileManager.default.removeItem(at: url)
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
            return try files.listFiles(in: parent.isEmpty ? folder : folder.appendingPathComponent(parent, isDirectory: true))
                .map { base + $0 }.filter { $0.hasPrefix(prefix) && Self.isValidName($0) }
        } catch {
            throw ObjectStoreError.unavailable(error.localizedDescription)
        }
    }

    public func get(_ name: String) async throws -> Data {
        guard files.fileExists(at: url(name)) else { throw ObjectStoreError.notFound(name) }
        do { return try files.readData(at: url(name)) } catch {
            if !files.fileExists(at: url(name)) { throw ObjectStoreError.notFound(name) }
            throw ObjectStoreError.unavailable(error.localizedDescription)
        }
    }

    public func create(_ name: String, _ data: Data) async throws {
        guard Self.isValidName(name) else { throw ObjectStoreError.unavailable("invalid name \(name)") }
        let created: Bool
        do { created = try files.createFile(at: url(name), with: data) } catch {
            throw ObjectStoreError.unavailable(error.localizedDescription)
        }
        guard created else { throw ObjectStoreError.alreadyExists(name) }
    }

    public func delete(_ name: String) async throws {
        do { try files.removeItem(at: url(name)) } catch {
            throw ObjectStoreError.unavailable(error.localizedDescription)
        }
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
    func delete(_ name: String) async throws { try await base.delete(stored(name)) }
}
