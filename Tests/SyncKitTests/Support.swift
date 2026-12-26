import Automerge
import Foundation
import Testing
@testable import SyncKit

/// Secrets in memory, as the Keychain holds them in an app.
final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(_ name: String) throws -> Data? { lock.withLock { values[name] } }
    func write(_ name: String, _ data: Data) throws { lock.withLock { values[name] = data } }
    func remove(_ name: String) throws { lock.withLock { values[name] = nil } }
    var names: [String] { lock.withLock { values.keys.sorted() } }
    var deviceKeys: [String] { names.filter { $0.hasPrefix("device-keys/") } }
}

/// A clock tests can move.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_798_000_000)
    var now: Date { lock.withLock { current } }
    func advance(days: Double) { lock.withLock { current += days * 86400 } }
}

struct Stopped: Error {}

/// A store in memory that tests can look into, change and make fail.
final class MemoryStore: ObjectStore, @unchecked Sendable {
    private let lock = NSLock()
    private var objects: [String: Data] = [:]
    private var hidden: @Sendable (String) -> Bool = { _ in false }
    private var unsafe: @Sendable (String) -> Bool = { _ in false }
    private var countdown: Int?
    private var stopsAfterwards = false
    private(set) var writes = 0

    /// Makes the write after `count` more fail, before or after it's done,
    /// and every one that follows, as if the app had stopped there.
    func stop(after count: Int?, afterwards: Bool = false) { lock.withLock { (countdown, stopsAfterwards) = (count, afterwards) } }

    /// Leaves names out of listings and reads, as a store that lags does.
    func hide(_ isHidden: @escaping @Sendable (String) -> Bool = { _ in false }) { lock.withLock { hidden = isHidden } }

    /// Has names that aren't up yet, as iCloud Drive does.
    func keepHere(_ isHere: @escaping @Sendable (String) -> Bool = { _ in false }) { lock.withLock { unsafe = isHere } }

    func isStored(_ name: String) async throws -> Bool { lock.withLock { objects[name] != nil && !unsafe(name) } }

    private func write(_ change: () throws -> Void) throws {
        writes += 1
        guard let left = countdown else { return try change() }
        countdown = max(left - 1, 0)
        if left > 0 { return try change() }
        if stopsAfterwards {
            stopsAfterwards = false
            try change()
        }
        throw Stopped()
    }

    func list(_ prefix: String) async throws -> [String] { lock.withLock { objects.keys.filter { $0.hasPrefix(prefix) && !hidden($0) } } }

    func get(_ name: String) async throws -> Data {
        try lock.withLock {
            guard let data = objects[name], !hidden(name) else { throw ObjectStoreError.notFound(name) }
            return data
        }
    }

    func create(_ name: String, _ data: Data) async throws {
        #expect(Self.isValidName(name))
        try lock.withLock {
            try write {
                guard objects[name] == nil else { throw ObjectStoreError.alreadyExists(name) }
                objects[name] = data
            }
        }
    }

    func delete(_ name: String) async throws { try lock.withLock { try write { objects[name] = nil } } }

    var all: [String: Data] {
        get { lock.withLock { objects } }
        set { lock.withLock { objects = newValue } }
    }

    func names(_ kind: String) -> [String] { all.keys.filter { $0.hasPrefix(kind + "/") }.sorted() }
}

/// One device's view of a store that shows what others wrote only after a
/// while, each object on its own, as iCloud Drive does.
final class LaggingStore: ObjectStore, @unchecked Sendable {
    let base: MemoryStore
    private let lock = NSLock()
    private var random: Seeded
    /// Every other seed takes several objects at once, as iCloud does.
    private let limit: BatchLimit
    private var visible: Set<String>
    private var isLagging = true
    private var countdown: Int?

    init(_ base: MemoryStore, seed: Int) {
        self.base = base
        random = Seeded(seed)
        limit = seed % 2 == 0 ? BatchLimit(count: 3, bytes: 9_000_000) : .one
        visible = Set(base.all.keys)
    }

    func batchLimit() -> BatchLimit { limit }

    func stopLagging() { lock.withLock { isLagging = false } }

    /// Makes the write after `count` more fail, and every one that follows.
    func stop(after count: Int?) { lock.withLock { countdown = count } }

    private func countWrite() throws {
        try lock.withLock {
            guard let left = countdown else { return }
            if left == 0 { throw Stopped() }
            countdown = left - 1
        }
    }

    func list(_ prefix: String) async throws -> [String] {
        let names = try await base.list(prefix).sorted()
        return lock.withLock { names.filter(shows) }
    }

    /// Whether it shows the object by now. Call with the lock.
    private func shows(_ name: String) -> Bool {
        if !visible.contains(name), !isLagging || Int.random(in: 0..<3, using: &random) == 0 { visible.insert(name) }
        return visible.contains(name)
    }

    func get(_ name: String) async throws -> Data {
        guard lock.withLock({ shows(name) }) else { throw ObjectStoreError.notFound(name) }
        return try await base.get(name)
    }

    func create(_ name: String, _ data: Data) async throws {
        try countWrite()
        try await base.create(name, data)
        _ = lock.withLock { visible.insert(name) }
    }

    func delete(_ name: String) async throws {
        try countWrite()
        try await base.delete(name)
    }
}

func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("synckit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Notes have a text and tags every copy shares; other entities start empty.
let testApp = SyncApp(id: "com.example.notes") { id in
    id.kind == "note" ? Genesis("note/1") { document in
        _ = try document.putObject(obj: .ROOT, key: "text", ty: .Text)
        _ = try document.putObject(obj: .ROOT, key: "tags", ty: .Map)
    } : nil
}

func entityID(_ text: String) -> EntityID { EntityID(text)! }

final class TestDevice: @unchecked Sendable {
    let name: String
    private(set) var folder: URL
    let secrets = MemorySecrets()
    let store: any ObjectStore
    let clock: TestClock
    private(set) var engine: SyncEngine

    init(_ name: String, _ store: any ObjectStore, _ clock: TestClock) throws {
        self.name = name
        self.store = store
        self.clock = clock
        folder = try temporaryFolder()
        engine = try Self.make(name, folder, store, secrets, clock)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private static func make(_ name: String, _ folder: URL, _ store: any ObjectStore, _ secrets: MemorySecrets, _ clock: TestClock) throws -> SyncEngine {
        try SyncEngine(app: testApp, folder: folder, store: store, secrets: secrets, deviceName: name, deviceKind: "mac", usesEnclave: false,
                       clock: { clock.now })
    }

    /// Starts the app again.
    func restart() async throws {
        await engine.close()
        engine = try Self.make(name, folder, store, secrets, clock)
    }

    /// A copy of everything in the device's folder, as a backup has it.
    func backup() async throws -> URL {
        // Closed first: an engine that just opened may be removing leftover
        // files, and a copy fails when one goes while it's made.
        await engine.close()
        let copy = try temporaryFolder().appendingPathComponent("backup")
        try FileManager.default.copyItem(at: folder, to: copy)
        engine = try Self.make(name, folder, store, secrets, clock)
        return copy
    }

    func restore(_ backup: URL) async throws {
        folder = try temporaryFolder().appendingPathComponent("restored")
        try FileManager.default.copyItem(at: backup, to: folder)
        try await restart()
    }

    var id: String { get async { await engine.device } }

    func set(_ id: String, _ field: String, _ value: String?) async throws {
        try await engine.edit(entityID(id)) { document in
            if let value { try document.put(obj: .ROOT, key: field, value: .String(value)) } else { try document.delete(obj: .ROOT, key: field) }
        }
    }

    func value(_ id: String, _ field: String) async throws -> String? {
        try await engine.read(entityID(id)) { document -> String? in
            guard case .Scalar(.String(let text))? = try document.get(obj: .ROOT, key: field) else { return nil }
            return text
        } ?? nil
    }

    func write(_ id: String, text: String) async throws {
        try await engine.edit(entityID(id)) { document in
            guard case .Object(let object, .Text)? = try document.get(obj: .ROOT, key: "text") else { return }
            try document.updateText(obj: object, value: text)
        }
    }

    func text(_ id: String) async throws -> String? {
        try await engine.read(entityID(id)) { document -> String? in
            guard case .Object(let object, .Text)? = try document.get(obj: .ROOT, key: "text") else { return nil }
            return try document.text(obj: object)
        } ?? nil
    }

    /// Every living entity's content, by ID.
    func contents() async throws -> [String: String] {
        var result: [String: String] = [:]
        for id in try await engine.entities() { result[id.description] = try await engine.read(id) { render(.ROOT, .Map, $0) } }
        return result
    }

    @discardableResult
    func sync() async throws -> SyncReport {
        let report = try await engine.sync()
        try await engine.handled(report)
        return report
    }

    /// A blob's content, fetched if it isn't here.
    func blob(_ reference: BlobReference) async throws -> Data {
        try await engine.download(reference)
        return try await engine.read(reference)
    }

    /// A file of `size` bytes that differ by `seed`.
    func file(_ size: Int, seed: UInt8 = 1) throws -> URL {
        let url = folder.appendingPathComponent("source-\(UUID().uuidString)")
        try content(size, seed: seed).write(to: url)
        return url
    }
}

func content(_ size: Int, seed: UInt8) -> Data { Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 12) ^ seed }) }

/// A document's content as text, whatever is in it.
func render(_ object: ObjId, _ type: ObjType, _ document: Document) -> String {
    func value(_ value: Value) -> String {
        switch value {
        case .Object(let child, let type): render(child, type, document)
        case .Scalar(let scalar): "\(scalar)"
        }
    }
    switch type {
    case .Text: return "\"" + ((try? document.text(obj: object)) ?? "?") + "\""
    case .List: return "[" + ((try? document.values(obj: object)) ?? []).map(value).joined(separator: ",") + "]"
    case .Map:
        return "{" + document.keys(obj: object).sorted().map { key in
            key + ":" + ((try? document.get(obj: object, key: key))?.map(value) ?? "?")
        }.joined(separator: ",") + "}"
    }
}

/// A store and a clock shared by the devices of one test.
struct TestVault {
    let store = MemoryStore()
    let clock = TestClock()
    let code = RecoveryCode()

    func device(_ name: String) throws -> TestDevice { try TestDevice(name, store, clock) }

    /// The first device, with a few entities.
    func first(_ name: String = "Mac") async throws -> TestDevice {
        let device = try device(name)
        try await device.set("person:ada", "name", "Ada")
        try await device.write("note:hello", text: "Hello world")
        try await device.engine.start(savedCode: code)
        return device
    }

    /// The first device and others, all in step.
    func devices(_ names: String...) async throws -> [TestDevice] {
        var devices = [try await first(names[0])]
        for name in names.dropFirst() {
            let new = try device(name)
            try await pair(new, via: devices[0])
            devices.append(new)
        }
        try await settle(devices)
        return devices
    }

    /// Syncs until everyone has everything and knows that the others do.
    func settle(_ devices: [TestDevice], rounds: Int = 3) async throws {
        for _ in 0..<rounds { for device in devices { try await device.sync() } }
    }

    /// Adds `new` to the vault through `existing`, with a pairing code.
    func pair(_ new: TestDevice, via existing: TestDevice, keepingEdits: Bool = false) async throws {
        let code = PairingCode(app: testApp.id), offered = clock.now
        try await new.engine.requestToJoin(with: code, keepingEdits: keepingEdits)
        #expect(try await new.engine.continueJoining(with: code) == .waiting)
        #expect(try await existing.engine.joinRequest(for: code, offeredAt: offered) == nil)
        guard case .confirm(let number) = try await new.engine.continueJoining(with: code) else {
            Issue.record("no confirmation number")
            return
        }
        let request = try #require(try await existing.engine.joinRequest(for: code, offeredAt: offered))
        #expect(request.name == new.name)
        #expect(request.confirmation == number)
        try await existing.engine.approve(request, for: code, offeredAt: offered)
        // Approved on one side isn't enough.
        #expect(try await new.engine.continueJoining(with: code) == .confirm(number))
        try await new.engine.confirmJoining(with: code)
        #expect(try await new.engine.continueJoining(with: code) == .joined)
        try await new.sync()
    }
}

/// Checks that all devices hold the same.
func expectSame(_ devices: [TestDevice], _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let first = try await devices[0].contents()
    for device in devices.dropFirst() {
        let other = try await device.contents()
        #expect(other == first, comment ?? "\(device.name) differs from \(devices[0].name)", sourceLocation: sourceLocation)
    }
}

/// Random numbers that are the same every time for a seed.
struct Seeded: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: Int) { state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

/// Runs something while the engine waits for the store.
final class HookStore: ObjectStore, @unchecked Sendable {
    typealias Hook = @Sendable (String) async throws -> Void
    let base: MemoryStore
    private let lock = NSLock()
    private var hooks: (create: Hook?, created: Hook?, get: Hook?, delete: Hook?)

    init(_ base: MemoryStore) { self.base = base }

    /// Before and after an object is written, and before one is read or
    /// deleted.
    func on(create: Hook? = nil, created: Hook? = nil, get: Hook? = nil, delete: Hook? = nil) { lock.withLock { hooks = (create, created, get, delete) } }

    func list(_ prefix: String) async throws -> [String] { try await base.list(prefix) }

    func get(_ name: String) async throws -> Data {
        try await lock.withLock { hooks.get }?(name)
        return try await base.get(name)
    }

    func create(_ name: String, _ data: Data) async throws {
        try await lock.withLock { hooks.create }?(name)
        try await base.create(name, data)
        try await lock.withLock { hooks.created }?(name)
    }

    func delete(_ name: String) async throws {
        try await lock.withLock { hooks.delete }?(name)
        try await base.delete(name)
    }
}

struct Offline: Error {}

/// True the first time it's asked.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var isTaken = false
    func take() -> Bool {
        lock.withLock {
            defer { isTaken = true }
            return !isTaken
        }
    }
}

final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?
    var value: Value? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

extension PrivateKeys {
    /// The ID of the device with these keys.
    var id: String { publicKeys.deviceID }
}

extension PublicKeys {
    /// Bytes of the right sizes, which is all that others can check.
    static func madeUp() -> PublicKeys {
        func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }
        return PublicKeys(agreement: random(1216), mldsa: random(1952), p256: random(65))
    }
}
