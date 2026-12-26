#if canImport(CloudKit)
import CloudKit
import Foundation

extension CloudKitObjectStore {
    /// - Parameters:
    ///   - container: the iCloud container, such as `iCloud.com.example.app`.
    ///   - zone: the record zone, which holds nothing else.
    ///   - folder: where the list of names is saved, such as the engine's own.
    public init(container: String, zone: String = "SyncKit", folder: URL, secrets: any SecretStore) {
        self.init(database: CloudKitDatabase(container: container, zone: zone), folder: folder, secrets: secrets)
    }
}

/// The private CloudKit database. An object's name is its record's, with `.` in
/// place of `/`. Object names have no `.`.
actor CloudKitDatabase: CloudDatabase {
    private static let type = "SealedObject"
    /// CloudKit takes a request without a configuration for one that can wait,
    /// and sends it when it suits the system.
    private static let soon: CKOperation.Configuration = {
        let result = CKOperation.Configuration()
        result.qualityOfService = .userInitiated
        return result
    }()

    private let container: CKContainer
    private let database: CKDatabase
    private let zone: CKRecordZone.ID

    init(container: String, zone: String) {
        self.container = CKContainer(identifier: container)
        database = self.container.privateCloudDatabase
        self.zone = CKRecordZone.ID(zoneName: zone)
    }

    private func id(_ name: String) -> CKRecord.ID { CKRecord.ID(recordName: name.replacingOccurrences(of: "/", with: "."), zoneID: zone) }
    private static func name(_ id: CKRecord.ID) -> String { id.recordName.replacingOccurrences(of: ".", with: "/") }

    func account() async throws -> String {
        let container = container
        return try await attempt { _ in try await container.userRecordID().recordName }
    }

    func changes(after token: Data?) async throws -> CloudChanges {
        let zone = zone
        let since = try token.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
        return try await attempt { database in
            // Without any desired keys, only the names come back.
            let changes = try await database.recordZoneChanges(inZoneWith: zone, since: since, desiredKeys: [])
            return CloudChanges(saved: changes.modificationResultsByID.keys.map(Self.name), deleted: changes.deletions.map { Self.name($0.recordID) },
                                token: try NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true), hasMore: changes.moreComing)
        }
    }

    func save(_ objects: [NewObject]) async throws -> [(any Error)?] {
        let ids = objects.map { id($0.name) }, folder = FileManager.default.temporaryDirectory
        let assets = objects.map { $0.data.count > CloudKitObjectStore.inlineLimit ? folder.appendingPathComponent(UUID().uuidString) : nil }
        defer { for case let file? in assets { try? FileManager.default.removeItem(at: file) } }
        // Sealed already.
        for case (let object, let file?) in zip(objects, assets) { try object.data.write(to: file) }
        do {
            return try await database.configuredWith(configuration: Self.soon) { database in
                let records = objects.indices.map { index in
                    let record = CKRecord(recordType: Self.type, recordID: ids[index])
                    if let file = assets[index] { record["file"] = CKAsset(fileURL: file) } else { record["data"] = objects[index].data }
                    return record
                }
                // Fails when a record exists, because a new one has no change
                // tag. The others are saved all the same.
                let (saved, _) = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
                return ids.map { id in
                    switch saved[id] {
                    case .success?: nil
                    case .failure(let error)?: Self.translateSaving(error)
                    case nil: CloudError.unavailable("iCloud didn't answer")
                    }
                }
            }
        } catch { throw Self.translateSaving(error) }
    }

    /// Says how long to wait, which only the store does for what it saves.
    private static func translateSaving(_ error: any Error) -> any Error {
        guard let error = error as? CKError else { return error }
        if error.code == .limitExceeded { return CloudError.tooLarge }
        return error.retryAfterSeconds.map { CloudError.busy($0) } ?? translate(error)
    }

    func fetch(_ name: String) async throws -> Data {
        let id = id(name)
        return try await attempt { database in
            let record = try await database.record(for: id)
            if let data = record["data"] as? Data { return data }
            guard let file = (record["file"] as? CKAsset)?.fileURL else { throw CloudError.notFound }
            return try Data(contentsOf: file)
        }
    }

    func delete(_ name: String) async throws {
        let id = id(name)
        try await attempt { database in _ = try await database.deleteRecord(withID: id) }
    }

    func makeZone() async throws {
        let zone = zone
        try await attempt { database in _ = try await database.save(CKRecordZone(zoneID: zone)) }
    }

    func subscribe() async throws {
        let name = "synckit-" + zone.zoneName
        try await attempt { database in
            let subscription = CKDatabaseSubscription(subscriptionID: name), info = CKSubscription.NotificationInfo()
            info.shouldSendContentAvailable = true
            subscription.notificationInfo = info
            _ = try await database.save(subscription)
        }
    }

    /// Tries again when iCloud asks for a short wait.
    private func attempt<T: Sendable>(_ body: @Sendable (CKDatabase) async throws -> T) async throws -> T {
        var tries = 0
        while true {
            tries += 1
            do { return try await database.configuredWith(configuration: Self.soon, body: body) } catch let error as CKError {
                guard tries < 3, let wait = error.retryAfterSeconds, wait <= 5 else { throw Self.translate(error) }
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }

    private static func translate(_ error: CKError) -> any Error {
        if error.code == .partialFailure, let inner = error.partialErrorsByItemID?.values.lazy.compactMap({ $0 as? CKError }).first(where: { $0.code != .batchRequestFailed }) {
            return translate(inner)
        }
        return switch error.code {
        case .serverRecordChanged: CloudError.exists
        case .unknownItem: CloudError.notFound
        case .zoneNotFound: CloudError.noZone
        case .userDeletedZone: CloudError.cleared
        case .changeTokenExpired: CloudError.tokenExpired
        case .operationCancelled: CancellationError()
        case .notAuthenticated: CloudError.unavailable(CloudKitObjectStore.signedOut)
        case .quotaExceeded: CloudError.unavailable(CloudKitObjectStore.storageFull)
        case .networkUnavailable, .networkFailure: CloudError.unavailable("No connection")
        case .serviceUnavailable, .requestRateLimited, .zoneBusy, .accountTemporarilyUnavailable: CloudError.unavailable("iCloud is busy")
        default: CloudError.unavailable(error.localizedDescription)
        }
    }
}
#endif
