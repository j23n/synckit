import Automerge
import Foundation
import SyncKit
import Testing
@testable import SyncKitUI

final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(_ name: String) throws -> Data? { lock.withLock { values[name] } }
    func write(_ name: String, _ data: Data) throws { lock.withLock { values[name] = data } }
    func remove(_ name: String) throws { lock.withLock { values[name] = nil } }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_798_000_000)
    var now: Date { lock.withLock { current } }
    func advance(days: Double) { lock.withLock { current += days * 86400 } }
}

/// A folder as the store, which can fail as iCloud does.
final class TestStore: ObjectStore, @unchecked Sendable {
    private let base: FolderObjectStore
    private let lock = NSLock()
    private var failure: (any Error)?
    /// What it shows, while it lags behind the others.
    private var visible: Set<String>?
    init(_ folder: URL) { base = FolderObjectStore(folder: folder) }

    /// Objects with this in their name don't go up until it's `nil`.
    var held: String? {
        get { lock.withLock { heldName } }
        set { lock.withLock { heldName = newValue } }
    }
    private var heldName: String?

    func fail(_ error: (any Error)?) { lock.withLock { failure = error } }
    /// Hides what others write from now on, until `catchUp`.
    func lag() async throws {
        let names = Set(try await base.list(""))
        lock.withLock { visible = names }
    }
    func catchUp() { lock.withLock { visible = nil } }
    private func shows(_ name: String) -> Bool { lock.withLock { visible?.contains(name) ?? true } }
    private func check() throws { if let failure = lock.withLock({ failure }) { throw failure } }

    func list(_ prefix: String) async throws -> [String] { try check(); return try await base.list(prefix).filter(shows) }
    func get(_ name: String) async throws -> Data { try check(); guard shows(name) else { throw ObjectStoreError.notFound(name) }; return try await base.get(name) }
    func create(_ name: String, _ data: Data) async throws {
        while let held, name.contains(held) { try await Task.sleep(for: .milliseconds(5)) }
        try check()
        try await base.create(name, data)
        _ = lock.withLock { visible?.insert(name) }
    }
    func delete(_ name: String) async throws { try check(); try await base.delete(name) }
}

let notes = SyncAppInfo(name: "Notes", tagline: "Your own notes", content: "notes", isPlural: true)

/// The smallest app: notes with a title.
final class NotesService: SyncService, @unchecked Sendable {
    let engine: SyncEngine
    let store: TestStore
    var cloud: CloudKitObjectStore? { nil }
    let places: SyncPlaceStore?
    /// Set for a build without any store.
    var lacksStore = false
    var hasStore: Bool { !lacksStore && places?.hasStore ?? true }
    var reloads = 0
    var startedAgain = 0
    var failures: [SyncWork] = []
    var storage: [SyncStoragePart] = []
    var bytes: Int64?
    /// Shown instead of the engine's.
    var shownPhase: SyncEngine.Phase?
    var phase: SyncEngine.Phase { get async { if let shownPhase { shownPhase } else { await engine.phase } } }

    init(_ engine: SyncEngine, _ store: TestStore, _ places: SyncPlaceStore? = nil) { (self.engine, self.store, self.places) = (engine, store, places) }

    func contents() async -> SyncContents? {
        let count = ((try? await engine.entities()) ?? []).count
        return count > 0 ? SyncContents("\(count) notes", bytes: bytes) : nil
    }
    func ownStorage() async -> [SyncStoragePart] { storage }
    func title(of id: EntityID) async -> String? { await title(id) }
    func apply(_ report: SyncReport) async throws {}
    func reload() async throws { reloads += 1 }
    func failed(_ work: SyncWork, _ error: any Error) async { failures.append(work) }
    func startAgain() async throws {
        startedAgain += 1
        if let places, places.serviceKind != nil { return try await places.startAgain() }
        store.fail(nil)
    }

    func title(_ id: EntityID) async -> String? {
        try? await engine.read(id) { document -> String? in
            guard case .Scalar(.String(let text))? = try document.get(obj: .ROOT, key: "title") else { return nil }
            return text
        } ?? nil
    }

    @discardableResult
    func add(_ title: String) async throws -> EntityID {
        let id = try #require(EntityID.random(kind: "note"))
        try await rename(id, title)
        return id
    }
    func rename(_ id: EntityID, _ title: String) async throws { try await engine.edit(id) { try $0.put(obj: .ROOT, key: "title", value: .String(title)) } }
    func titles() async throws -> [String] {
        var result: [String] = []
        for id in try await engine.entities() { if let title = await title(id) { result.append(title) } }
        return result.sorted()
    }
}

/// Devices that share a store.
@MainActor
struct TestPlace {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SyncKitUITests-\(UUID().uuidString)")
    let clock = TestClock()

    func device(_ name: String, kind: String = "iphone", confirms: Bool = true, mayUseFolder: Bool = false, hasCloud: Bool = true, web: FakeService? = nil) throws -> TestDevice {
        let store = TestStore(folder.appendingPathComponent("store")), clock = clock
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("store"), withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: "SyncKitUITests-\(UUID().uuidString)"))
        let secrets = MemorySecrets(), services = web?.services(folder.appendingPathComponent("\(name) services"), secrets)
        let places = mayUseFolder || web != nil ? SyncPlaceStore(cloud: hasCloud ? store : nil, folderName: "Notes Sync", reach: LocalFolderReach(), services: services, defaults: defaults) : nil
        let engine = try SyncEngine(app: SyncApp(id: "test.notes"), folder: folder.appendingPathComponent(name), store: places ?? store, secrets: secrets,
                                    deviceName: name, deviceKind: kind, usesEnclave: false) { clock.now }
        let service = NotesService(engine, store, places)
        let model = SyncModel(app: notes, service: service, defaults: defaults, device: SyncText.noun(kind), pairingInterval: .milliseconds(20),
                              clock: { clock.now }) { _ in confirms }
        return TestDevice(model: model, service: service, store: store)
    }

    /// The first device, with sync on.
    func first(_ name: String = "Mac", code: RecoveryCode = RecoveryCode()) async throws -> TestDevice {
        let device = try device(name, kind: "mac")
        try await device.service.add("From \(name)")
        try await device.service.start(savedCode: code, besidesOthers: false)
        await device.model.start()
        return device
    }

    /// Adds `new` through `old`, with the steps that the sheets run.
    func pair(_ new: TestDevice, via old: TestDevice, keepingEdits: Bool = true) async throws {
        let offer = AddDeviceFlow(old.model), join = JoinFlow(new.model)
        await offer.begin()
        guard case .code(let code)? = offer.step else { throw Unexpected() }
        #expect(await join.use(code.text))
        if case .question = join.step { join.begin(keepingEdits: keepingEdits) }
        try await until { if case .number = join.step { true } else { false } }
        try await until { if case .number = offer.step { true } else { false } }
        guard case .number(let mine) = join.step, case .number(let theirs)? = offer.step else { throw Unexpected() }
        #expect(mine == theirs.number)
        await join.confirm()
        await offer.approve()
        #expect(offer.step == .added(theirs.name))
        try await until { join.step == .joined && new.model.status.phase == .on && !new.model.isSyncing }
    }
}

struct Unexpected: Error {}

@MainActor
struct TestDevice {
    let model: SyncModel
    let service: NotesService
    let store: TestStore
    var cards: [String] { model.cards.map(\.id) }
}

/// Waits for something that happens in a task of its own.
@MainActor
func until(_ isTrue: () -> Bool) async throws {
    for _ in 0..<1000 {
        if isTrue() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("It didn't happen in 10 seconds")
    throw Unexpected()
}
