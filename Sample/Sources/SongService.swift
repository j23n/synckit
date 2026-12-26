import Automerge
import Foundation
import Observation
import SyncKit
import SyncKitUI

/// What an app writes to use the shared screens: what's here, what a thing is
/// called, and how to show what changed. The rest has defaults.
struct SongService: SyncService {
    let engine: SyncEngine
    let songs: SongList
    /// An app returns its `CloudKitObjectStore`. In the sample, a folder for
    /// both devices stands in for iCloud.
    var cloud: CloudKitObjectStore? { nil }
    let places: SyncPlaceStore?

    func contents() async -> SyncContents? {
        let count = ((try? await engine.entities()) ?? []).count
        return count == 0 ? nil : SyncContents(count == 1 ? "1 song" : "\(count) songs")
    }

    func title(of id: EntityID) async -> String? {
        try? await engine.read(id) { document -> String? in
            guard case .Scalar(.String(let title))? = try document.get(obj: .ROOT, key: "title") else { return nil }
            return title
        } ?? nil
    }

    func apply(_ report: SyncReport) async throws { if !report.changed.isEmpty { try await reload() } }

    func reload() async throws {
        var titles: [String] = []
        for id in try await engine.entities() { if let title = await title(of: id) { titles.append(title) } }
        await songs.show(titles.sorted())
    }
}

@MainActor @Observable
final class SongList {
    private(set) var titles: [String] = []
    func show(_ titles: [String]) { self.titles = titles }
}

/// One made-up device.
@MainActor
final class Device: Identifiable {
    let id: String
    let songs = SongList()
    let model: SyncModel
    private let service: SongService
    private var added = 0

    init(_ name: String, in place: URL) throws {
        id = name
        let store = place.appending(path: "Store")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: "Sample-\(UUID().uuidString)") ?? .standard
        let places = SyncPlaceStore(cloud: FolderObjectStore(folder: store), folderName: "Songbook Sync", reach: PickedFolderReach(), defaults: defaults)
        let engine = try SyncEngine(app: SyncApp(id: "org.example.songbook"), folder: place.appending(path: name), store: places,
                                    secrets: MemorySecrets(), deviceName: name, deviceKind: SyncText.deviceKind, usesEnclave: false)
        service = SongService(engine: engine, songs: songs, places: places)
        model = SyncModel(app: .sample, service: service, defaults: defaults)
    }

    func addSong() {
        guard let song = EntityID.random(kind: "song") else { return }
        added += 1
        let title = "Song \(added) from \(id)"
        Task {
            try? await service.engine.edit(song) { try $0.put(obj: .ROOT, key: "title", value: .String(title)) }
            try? await service.reload()
            model.requestSync()
        }
    }
}

/// Only for the sample: an app uses `KeychainSecretStore`.
private final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(_ name: String) throws -> Data? { lock.withLock { values[name] } }
    func write(_ name: String, _ data: Data) throws { lock.withLock { values[name] = data } }
    func remove(_ name: String) throws { lock.withLock { values[name] = nil } }
}
