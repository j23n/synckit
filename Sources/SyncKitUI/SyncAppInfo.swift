import Foundation
import SyncKit

/// What the shared screens say about an app, in the app's own words.
public struct SyncAppInfo: Sendable, Equatable {
    /// Such as `LocalMusic`.
    public var name: String
    /// One line for the first launch, such as `Your own music, on your own
    /// devices`.
    public var tagline: String
    /// What the app holds, for the middle of a sentence: `music`, `photos`.
    public var content: String
    /// Whether that's a plural: `your photos are`, but `your music is`.
    public var isPlural: Bool
    /// How to get to ``SyncView`` in the app, on another device, such as `open
    /// Settings, then Sync`.
    public var wayToSync: String
    /// Whether a device's backup holds the library. SyncKit's own folder isn't
    /// in it.
    public var isInBackups: Bool
    /// Whether the app keeps the library in files of its own, too. Then nothing
    /// is lost when SyncKit's folder can't be opened, and
    /// ``SyncOpeningFailureView`` says so.
    public var keepsOwnLibrary: Bool
    /// Whether the person can go on changing things while a device that just
    /// joined is getting the library. The app keeps those edits then, and hands
    /// them over once ``SyncModel/isGettingLibrary`` is over: SyncKit takes none
    /// before.
    public var takesEditsEarly: Bool

    public init(name: String, tagline: String, content: String, isPlural: Bool, wayToSync: String = "open Settings, then Sync", isInBackups: Bool = false,
                keepsOwnLibrary: Bool = false, takesEditsEarly: Bool = false) {
        self.name = name
        self.tagline = tagline
        self.content = content
        self.isPlural = isPlural
        self.wayToSync = wayToSync
        self.isInBackups = isInBackups
        self.keepsOwnLibrary = keepsOwnLibrary
        self.takesEditsEarly = takesEditsEarly
    }

    /// What to know while the library arrives.
    var arrivalNote: String {
        takesEditsEarly ? "What you change here goes along once it has arrived." : "You can’t change anything here until it has arrived."
    }

    var isOrAre: String { isPlural ? "are" : "is" }
    var itOrThem: String { isPlural ? "them" : "it" }
}

/// What is in the library on this device.
public struct SyncContents: Sendable, Equatable {
    /// Such as `212 songs and 9 playlists`.
    public var text: String
    /// How much iCloud storage it needs. Without it, the screens say what the
    /// library takes on this device. An app whose ``SyncService/ownStorage()``
    /// has something that doesn't sync, such as backups, gives the size here.
    public var bytes: Int64?

    public init(_ text: String, bytes: Int64? = nil) {
        self.text = text
        self.bytes = bytes
    }
}

/// One kind of data that takes room on this device.
public struct SyncStoragePart: Sendable, Equatable {
    /// Such as `Messages and photos`.
    public var title: String
    public var bytes: Int64

    public init(_ title: String, bytes: Int64) {
        self.title = title
        self.bytes = bytes
    }

    /// Adds up files, and folders with everything in them. What isn't there
    /// counts as nothing. An SQLite database has a `-wal` and a `-shm` file
    /// next to it.
    public init(_ title: String, files: [URL]) {
        self.init(title, bytes: files.reduce(0) { $0 + LocalSize.bytes(at: $1) })
    }
}

/// What the library takes on this device: SyncKit's folder, and what the app
/// keeps beside it.
struct SyncStorage: Sendable, Equatable {
    /// Those that take any room.
    let parts: [SyncStoragePart]

    init(_ size: LocalSize, own: [SyncStoragePart], app: SyncAppInfo) {
        let shared = app.keepsOwnLibrary ? [SyncStoragePart("Sync’s copy", bytes: size.blobs + size.database)]
            : [SyncStoragePart("Files", bytes: size.blobs), SyncStoragePart("Database", bytes: size.database)]
        parts = (own + shared).filter { $0.bytes > 0 }
    }

    var total: Int64 { parts.reduce(0) { $0 + $1.bytes } }
    /// What the total is made of. Nothing when it's all one.
    var details: [SyncStoragePart] { parts.count > 1 ? parts : [] }
}

/// How far something has come, in the app's own unit.
public struct SyncProgress: Sendable, Equatable {
    public var done: Int
    public var total: Int
    /// A plural, such as `songs`.
    public var unit: String

    public init(done: Int, total: Int, unit: String) {
        self.done = done
        self.total = total
        self.unit = unit
    }

    var fraction: Double { total > 0 ? min(max(Double(done) / Double(total), 0), 1) : 0 }
}

/// The files that are still on their way.
public struct SyncTransfers: Sendable, Equatable {
    /// How many files other devices don't have yet.
    public var uploadsLeft: Int
    /// What this device fetches. `nil` when there's nothing to fetch.
    public var download: SyncProgress?

    public init(uploadsLeft: Int = 0, download: SyncProgress? = nil) {
        self.uploadsLeft = uploadsLeft
        self.download = download
    }
}

/// What to ask before this device joins a library or recovers one.
public enum SyncJoinQuestion: Sendable, Equatable {
    /// Nothing. What's here goes along: there is nothing, or this device was in
    /// the library before, and may have edits that hadn't gone out.
    case none
    /// Whether to add what's here to the library, or to remove it.
    case addOrRemove(SyncContents)
    /// The library takes the place of what's here. `note` says what becomes of
    /// it, such as `A copy stays in the app's backups.`
    case replace(SyncContents, note: String)
}
