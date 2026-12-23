import Foundation

/// A copy on this device from before 23 December 2026, when a device's ID came
/// to follow from its keys and a blob's file to be named after its whole
/// reference. An app that was being tested has such copies.
struct EarlierCopy: Decodable {
    /// The vault it was in. The format has changed since, so its devices can't
    /// go on together.
    var vault: String?

    /// Whether `state` is what such a copy remembers. It lacks what this
    /// version always writes.
    init?(state: Data) {
        guard let copy = try? Wire.decode(Self.self, from: state) else { return nil }
        self = copy
    }

    /// Gives the blobs' files the names they have now. Files that have them
    /// already stay, so this can stop anywhere and run again.
    ///
    /// - Parameter references: every blob that the copy refers to.
    static func renameBlobs(in folder: URL, _ references: [String]) throws {
        for reference in references.compactMap({ BlobReference($0) }) {
            for suffix in ["", ".part"] {
                let old = folder.appendingPathComponent(reference.keyName + suffix), new = folder.appendingPathComponent(reference.fileName + suffix)
                guard FileManager.default.fileExists(atPath: old.path), !FileManager.default.fileExists(atPath: new.path) else { continue }
                try FileManager.default.moveItem(at: old, to: new)
            }
        }
        if FileManager.default.fileExists(atPath: folder.path) { try syncToDisk(folder) }
    }
}
