#if canImport(Darwin)
import Foundation

/// Reaches a store's folder through file coordination, for a folder in
/// iCloud Drive or one that another app keeps in step: it fetches files that
/// aren't on this device yet, and says which ones haven't gone up.
///
/// A folder it can't reach never looks like an empty one: the engine would
/// take that for a store that lost everything.
public struct CoordinatedFolderAccess: FolderAccess {
    /// A folder that is there whenever the store can be reached.
    public let anchor: URL
    /// How long to wait for a file to come down before trying another time.
    public var patience: TimeInterval
    /// How long to wait until nobody else uses a file. Without a limit, one
    /// that is never let go would keep a sync from ever ending.
    public var lockPatience: TimeInterval

    /// - Parameter anchor: a folder that is there whenever the store can be
    ///   reached, such as the folder the person picked or the app's iCloud
    ///   container. The store's own folder is that one or lies inside it, and
    ///   may be missing until the first object is written.
    public init(inside anchor: URL, patience: TimeInterval = 60, lockPatience: TimeInterval = 20) {
        self.anchor = anchor
        self.patience = patience
        self.lockPatience = lockPatience
    }

    /// Coordination blocks its thread, so it stays off Swift's own. The
    /// person may be waiting for the first sync.
    private static let queue = DispatchQueue(label: "SyncKit.CoordinatedFolderAccess", qos: .userInitiated, attributes: .concurrent)

    private func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    public func listFiles(in folder: URL) async throws -> [String] {
        try await run {
            do {
                _ = try folder.checkResourceIsReachable()
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // There are no files while nobody has made the folder. When
                // the anchor can't be listed either, there's no telling.
                guard (try? FileManager.default.contentsOfDirectory(atPath: anchor.path)) != nil else {
                    throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: anchor.path])
                }
                return []
            }
            let files = try Self.files(in: folder, path: "")
            guard files.isEmpty else { return files }
            // The first look into a folder from a bookmark may show nothing,
            // although there are files.
            Thread.sleep(forTimeInterval: 0.2)
            return try Self.files(in: folder, path: "")
        }
    }

    /// Lists with `contentsOfDirectory`, because an enumerator resolves links
    /// and leaves the folder that the app may read.
    private static func files(in folder: URL, path: String) throws -> [String] {
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        } catch CocoaError.fileReadNoSuchFile {
            // Its last file was deleted just now.
            return []
        }
        var result: [String] = []
        for item in contents {
            if try item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                result += try files(in: item, path: path + item.lastPathComponent + "/")
            } else {
                result.append(path + realName(of: item.lastPathComponent))
            }
        }
        return result
    }

    /// A file that iCloud Drive hasn't fetched may show as `.<name>.icloud`.
    static func realName(of name: String) -> String {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 else { return name }
        return String(name.dropFirst().dropLast(7))
    }

    private static func placeholder(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    private static func exists(_ url: URL) -> Bool {
        [url, placeholder(for: url)].contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    public func fileExists(at url: URL) async -> Bool { Self.exists(url) }

    public func readData(at url: URL) async throws -> Data {
        try await fetch(url)
        return try await run {
            try Self.coordinate(for: lockPatience) { coordinator, error in
                var result: Result<Data, any Error>?
                coordinator.coordinate(readingItemAt: url, options: [], error: &error) { url in
                    result = Result { try Data(contentsOf: url) }
                }
                return result
            }
        }
    }

    /// Waits until the file is on this device. Reading it at once would block
    /// for as long as there's no connection.
    private func fetch(_ url: URL) async throws {
        let deadline = Date(timeIntervalSinceNow: patience)
        var hasAsked = false
        while !Self.isHere(url) {
            guard Self.exists(url) else { throw CocoaError(.fileReadNoSuchFile) }
            if !hasAsked { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
            hasAsked = true
            guard Date() < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private static func isHere(_ url: URL) -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true, let status = values.ubiquitousItemDownloadingStatus else { return true }
        return status != .notDownloaded
    }

    public func createFile(at url: URL, with data: Data) async throws -> Bool {
        try await run {
            // Written here first, so that nobody sees half a file.
            let scratch = try scratchFolder(), temporary = scratch.appendingPathComponent("object")
            defer { try? FileManager.default.removeItem(at: scratch) }
            try data.write(to: temporary)
            // Whoever sent it forgets it now, so it must survive a power cut.
            try syncToDisk(temporary)
            return try Self.coordinate(for: lockPatience) { coordinator, error in
                var result: Result<Bool, any Error>?
                coordinator.coordinate(writingItemAt: url, options: [], error: &error) { url in
                    result = Result {
                        if Self.exists(url) { return false }
                        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        do {
                            try FileManager.default.moveItem(at: temporary, to: url)
                            return true
                        } catch CocoaError.fileWriteFileExists {
                            return false
                        }
                    }
                }
                return result
            }
        }
    }

    /// A new folder for a file on its way into the store. It's on the
    /// store's volume where the system offers one there, because only a move
    /// within a volume shows the whole file at once.
    private func scratchFolder() throws -> URL {
        if let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: anchor, create: true) {
            return folder
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    public func removeFile(at url: URL, in folder: URL) async throws {
        try await run {
            if Self.exists(url) {
                try Self.coordinate(for: lockPatience) { coordinator, error in
                    var result: Result<Void, any Error>?
                    coordinator.coordinate(writingItemAt: url, options: .forDeleting, error: &error) { url in
                        result = Result {
                            do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
                        }
                    }
                    return result
                }
            }
            // `rmdir` leaves a folder that isn't empty.
            var parent = url.deletingLastPathComponent()
            while parent.path.hasPrefix(folder.path + "/"), rmdir(parent.path) == 0 { parent.deleteLastPathComponent() }
        }
    }

    /// What the system says about whether a file is up. `nil` when it can't
    /// tell, such as in a folder of an app that doesn't say.
    private func uploadStatus(of url: URL) throws -> Bool? {
        var url = url
        url.removeAllCachedResourceValues()
        // One that isn't here came from there.
        guard FileManager.default.fileExists(atPath: url.path) else { return Self.exists(url) }
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey])
        if values.isUbiquitousItem == true { return values.ubiquitousItemIsUploaded }
        // Just moved into a cloud folder, which hasn't noticed it yet.
        return try Self.tellsUploads(anchor) ? false : nil
    }

    /// Whether the folder is one whose files say when they are up: in iCloud
    /// Drive, or of another app that says so.
    static func tellsUploads(_ folder: URL) throws -> Bool {
        var folder = folder
        folder.removeAllCachedResourceValues()
        return try folder.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem == true
    }

    /// Where the system can't tell, a file counts as safe once it's written.
    /// Otherwise older logs would stay forever, and a recovery wouldn't end.
    public func isUploaded(at url: URL) async throws -> Bool { try uploadStatus(of: url) ?? true }

    public func isConfirmed(at url: URL) async throws -> Bool { try uploadStatus(of: url) ?? false }

    /// Fails for a file that is in use, or that the person keeps downloaded.
    public func dropCopy(of url: URL) async throws {
        try await run {
            guard FileManager.default.fileExists(atPath: url.path), Self.isHere(url),
                  try url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem == true else { return }
            try FileManager.default.evictUbiquitousItem(at: url)
        }
    }

    /// `NSFileCoordinator.cancel()` may be called from any thread.
    private struct Coordinator: @unchecked Sendable {
        let value = NSFileCoordinator(filePresenter: nil)
    }

    /// Runs one coordinated access and throws its error, or the one that kept
    /// it from running. An access that has begun isn't cut off.
    private static func coordinate<T>(for lockPatience: TimeInterval,
                                      _ access: (NSFileCoordinator, inout NSError?) -> Result<T, any Error>?) throws -> T {
        let coordinator = Coordinator()
        let timeout = Task.detached {
            try await Task.sleep(for: .seconds(lockPatience))
            coordinator.value.cancel()
        }
        defer { timeout.cancel() }
        var error: NSError?
        let result = access(coordinator.value, &error)
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}
#endif
