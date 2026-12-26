import Crypto
import Foundation

/// The files that an account has for the app, up to where `cursor` says.
struct ServiceListing: Sendable, Equatable {
    /// The account that it's of.
    var account: String
    /// The app's folders that were found, the one to write into first. For
    /// Nextcloud, every folder with what its ETag was.
    var folders: [Folder] = []
    var cursor: Cursor?
    /// When everything was listed, for a service that can't say what changed.
    var listedAt: Date?
    /// The objects' names, by the service's ID of each file. Two files may have
    /// one name.
    private(set) var files: [String: String] = [:]
    private var ids: [String: Set<String>] = [:]

    struct Folder: Codable, Sendable, Equatable {
        var id: String
        var tag: String?
    }

    enum Cursor: Codable, Sendable, Equatable {
        /// In the middle of listing everything. `then` is where the changes
        /// since it began start.
        case page(String?, then: String?)
        case changes(String)
    }

    init(account: String) { self.account = account }

    var names: Dictionary<String, Set<String>>.Keys { ids.keys }
    func ids(of name: String) -> Set<String> { ids[name] ?? [] }

    mutating func add(_ id: String, _ name: String) {
        remove(id)
        files[id] = name
        ids[name, default: []].insert(id)
    }

    mutating func remove(_ id: String) {
        guard let name = files.removeValue(forKey: id) else { return }
        ids[name]?.remove(id)
        if ids[name]?.isEmpty == true { ids[name] = nil }
    }

    mutating func removeAll() { (files, ids) = ([:], [:]) }
}

extension ServiceListing: Codable {
    private enum CodingKeys: CodingKey { case account, folders, cursor, listedAt, files }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(account: try values.decode(String.self, forKey: .account))
        folders = try values.decode([Folder].self, forKey: .folders)
        cursor = try values.decodeIfPresent(Cursor.self, forKey: .cursor)
        listedAt = try values.decodeIfPresent(Date.self, forKey: .listedAt)
        for (id, name) in try values.decode([String: String].self, forKey: .files) { add(id, name) }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(account, forKey: .account)
        try values.encode(folders, forKey: .folders)
        try values.encodeIfPresent(cursor, forKey: .cursor)
        try values.encodeIfPresent(listedAt, forKey: .listedAt)
        try values.encode(files, forKey: .files)
    }
}

/// How an object's name is a file's: no service takes `/` in one.
enum ServiceFileName {
    static func file(_ name: String) -> String { name.replacingOccurrences(of: "/", with: ".") }

    /// `nil` for a file that isn't an object, such as one that the person put
    /// there.
    static func object(_ file: String) -> String? {
        guard !file.contains("/") else { return nil }
        let name = file.replacingOccurrences(of: ".", with: "/")
        return ServiceObjectStore.isValidName(name) ? name : nil
    }
}

/// A service's own way to keep files. ``ServiceObjectStore`` keeps the list.
protocol StorageService: Sendable {
    /// Brings the list one step further. `hasMore` asks for another step.
    /// Throws ``ServiceError/cleared`` when a folder that `listing` knows is
    /// gone and there's no other, and ``ServiceError/listExpired`` when it has to
    /// start again.
    func advance(_ listing: ServiceListing, now: Date) async throws -> (listing: ServiceListing, hasMore: Bool)
    /// Makes the app's folder unless `listing` has one, and returns it with it.
    func makeFolder(_ listing: ServiceListing) async throws -> ServiceListing
    /// Uploads a file, and returns its ID. Throws ``ServiceError/exists`` if the
    /// service can tell.
    func save(_ name: String, _ data: Data, _ listing: ServiceListing) async throws -> String
    /// `ids` is empty for an object that the list doesn't have yet.
    func fetch(_ name: String, _ ids: Set<String>, _ listing: ServiceListing) async throws -> Data
    func delete(_ name: String, _ ids: Set<String>, _ listing: ServiceListing) async throws
    /// How many bytes the account has left. `nil` when it doesn't say.
    func roomLeft() async throws -> Int64?
    /// Ends this device's access, when the service can do it for one device alone.
    func signOut() async
}
