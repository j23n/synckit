import Foundation

/// How many bytes SyncKit's folder takes on this device. What the app keeps
/// somewhere else isn't in it.
public struct LocalSize: Sendable, Equatable {
    /// The content of the blobs that are on this device, and of those that are
    /// partly down.
    public let blobs: Int64
    /// Everything else: the entities with their history, and what sync has to
    /// remember.
    public let database: Int64

    /// For an app that replaces `SyncService.localSize()`, such as one whose
    /// engine isn't always there.
    public init(blobs: Int64, database: Int64) { (self.blobs, self.database) = (blobs, database) }

    /// The bytes of a file, or of all files in a folder and the folders in it.
    /// 0 for one that isn't there, such as one deleted meanwhile.
    package static func bytes(at url: URL) -> Int64 {
        // Foundation reads much more about each file, and a photo library has
        // very many.
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        guard info.st_mode & S_IFMT == S_IFDIR else { return Int64(info.st_size) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.reduce(0) { sum, name in sum + releasing { bytes(at: url.appendingPathComponent(name)) } }
    }
}

extension SyncEngine {
    /// How much room this device's copy takes now. It looks at every file, so
    /// don't call it all the time.
    public nonisolated func localSize() async -> LocalSize {
        let blobs = folder.appendingPathComponent("blobs")
        let others = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent != "blobs" }
        return LocalSize(blobs: LocalSize.bytes(at: blobs), database: others.reduce(0) { $0 + LocalSize.bytes(at: $1) })
    }
}
