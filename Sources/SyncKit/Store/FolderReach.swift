import Foundation

/// How an app gets back to a folder that the person picked: with a bookmark,
/// because a path alone doesn't let it in again.
public protocol FolderReach: Sendable {
    /// Remembers a folder. Call it right where the picker hands it over.
    func bookmark(_ folder: URL) throws -> Data
    /// Finds the folder again, also when it was moved, and lets the app into it
    /// until ``close(_:)``. `renewed` replaces a bookmark that is out of date.
    func open(_ bookmark: Data) throws -> (folder: URL, renewed: Data?)
    func close(_ folder: URL)
    /// Reads and writes a store that lies inside the folder.
    func files(inside folder: URL) -> any FolderAccess
    /// Where the folder is, such as `iCloud Drive`, or `nil` when there's no
    /// name for it.
    func place(of folder: URL) -> String?
    /// Whether files there say when they have gone up.
    func tellsUploads(_ folder: URL) -> Bool
}

/// Folders by their path, for tests and for trying sync on one Mac.
public struct LocalFolderReach: FolderReach {
    public init() {}
    public func bookmark(_ folder: URL) throws -> Data { Data(folder.path.utf8) }
    public func open(_ bookmark: Data) throws -> (folder: URL, renewed: Data?) {
        let folder = URL(fileURLWithPath: String(decoding: bookmark, as: UTF8.self), isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { throw CocoaError(.fileReadNoSuchFile) }
        return (folder, nil)
    }
    public func close(_ folder: URL) {}
    public func files(inside folder: URL) -> any FolderAccess { LocalFolderAccess() }
    public func place(of folder: URL) -> String? { nil }
    public func tellsUploads(_ folder: URL) -> Bool { true }
}

#if canImport(Darwin)
/// Folders from the system's picker, with security-scoped bookmarks. On a Mac,
/// a sandboxed app needs the entitlements
/// `com.apple.security.files.user-selected.read-write` and
/// `com.apple.security.files.bookmarks.app-scope`.
public struct PickedFolderReach: FolderReach {
    // Only a Mac asks for these. Elsewhere every bookmark of a picked folder
    // is security-scoped.
    #if os(macOS)
    private static let creation: URL.BookmarkCreationOptions = .withSecurityScope
    private static let resolution: URL.BookmarkResolutionOptions = .withSecurityScope
    #else
    private static let creation: URL.BookmarkCreationOptions = .minimalBookmark
    private static let resolution: URL.BookmarkResolutionOptions = []
    #endif

    public init() {}

    public func bookmark(_ folder: URL) throws -> Data {
        let isOpen = folder.startAccessingSecurityScopedResource()
        defer { if isOpen { folder.stopAccessingSecurityScopedResource() } }
        return try folder.bookmarkData(options: Self.creation)
    }

    public func open(_ bookmark: Data) throws -> (folder: URL, renewed: Data?) {
        var isStale = false
        let folder = try URL(resolvingBookmarkData: bookmark, options: Self.resolution, bookmarkDataIsStale: &isStale)
        // Without it, the system says so for each file.
        _ = folder.startAccessingSecurityScopedResource()
        do { _ = try folder.checkResourceIsReachable() } catch {
            close(folder)
            throw error
        }
        return (folder, isStale ? try? folder.bookmarkData(options: Self.creation) : nil)
    }

    public func close(_ folder: URL) { folder.stopAccessingSecurityScopedResource() }

    public func files(inside folder: URL) -> any FolderAccess { CoordinatedFolderAccess(inside: folder) }

    public func place(of folder: URL) -> String? {
        if folder.path.contains("/com~apple~CloudDocs") { return SyncFolder.cloudDrive }
        return (try? folder.resourceValues(forKeys: [.ubiquitousItemContainerDisplayNameKey]))?.ubiquitousItemContainerDisplayName
    }

    public func tellsUploads(_ folder: URL) -> Bool { (try? CoordinatedFolderAccess.tellsUploads(folder)) ?? false }
}
#endif
