import Crypto
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Files in a folder of the person's account on a Nextcloud server, over WebDAV.
///
/// Nextcloud can't say what changed, but a folder's ETag changes with anything
/// inside it. So only folders with another ETag are listed again, and blobs are
/// spread over 256 folders.
struct NextcloudService: StorageService {
    let session: ServiceSession
    /// Such as `LocalMusic Sync`.
    let folderName: String

    private static let main = "main", blobs = "blobs"

    /// Where an object's file is, below the app's folder.
    static func path(_ name: String) -> String {
        guard name.hasPrefix("blob/") else { return main + "/" + ServiceFileName.file(name) }
        let first = SHA256.hash(data: Data(name.utf8)).first { _ in true } ?? 0
        return "\(blobs)/\(Data([first]).hex)/\(ServiceFileName.file(name))"
    }

    private func home() async throws -> String {
        let credentials = try await session.current()
        guard let server = credentials.server, let user = credentials.user else { throw ServiceError.signedOut }
        return server + "/remote.php/dav/files/" + WebForm.escape(user)
    }

    private func url(_ path: String) async throws -> URL {
        let parts = [folderName] + path.split(separator: "/").map(String.init)
        return try WebForm.url(try await home() + "/" + parts.map(WebForm.escape).joined(separator: "/"))
    }

    // MARK: The list

    func advance(_ listing: ServiceListing, now: Date) async throws -> (listing: ServiceListing, hasMore: Bool) {
        guard let root = try await children(of: "") else {
            guard listing.folders.isEmpty else { throw ServiceError.cleared }
            var next = listing
            next.removeAll()
            return (next, false)
        }
        let old = Dictionary(listing.folders.map { ($0.id, $0.tag) }) { first, _ in first }
        guard old[""] != root.tag else { return (listing, false) }
        var next = listing
        // The ETags are from before the files are listed. What changes
        // meanwhile changes them again.
        var folders: [ServiceListing.Folder] = [.init(id: "", tag: root.tag)], changed: [String] = [], isSame: Set<String> = []
        for item in root.items where item.isFolder && [Self.main, Self.blobs].contains(item.name) {
            folders.append(.init(id: item.name, tag: item.tag))
            guard old[item.name] != item.tag else {
                isSame.insert(item.name)
                continue
            }
            if item.name == Self.main { changed.append(item.name) } else {
                for shard in try await children(of: Self.blobs)?.items ?? [] where shard.isFolder {
                    let path = Self.blobs + "/" + shard.name
                    folders.append(.init(id: path, tag: shard.tag))
                    if old[path] == shard.tag { isSame.insert(path) } else { changed.append(path) }
                }
            }
        }
        if isSame.contains(Self.blobs) {
            for folder in listing.folders where folder.id.hasPrefix(Self.blobs + "/") {
                folders.append(folder)
                isSame.insert(folder.id)
            }
        }
        for (id, _) in listing.files where !isSame.contains(Self.parent(id)) { next.remove(id) }
        // A few at once: the first time it can be all 256.
        for start in stride(from: 0, to: changed.count, by: 6) {
            try await withThrowingTaskGroup(of: (String, [Item]).self) { group in
                for folder in changed[start..<min(start + 6, changed.count)] { group.addTask { (folder, try await children(of: folder)?.items ?? []) } }
                for try await (folder, items) in group {
                    for item in items where !item.isFolder {
                        // A copy of a file in another folder isn't the object.
                        if let name = ServiceFileName.object(item.name), Self.path(name) == folder + "/" + item.name { next.add(folder + "/" + item.name, name) }
                    }
                }
            }
        }
        next.folders = folders
        next.cursor = .changes(root.tag)
        return (next, false)
    }

    private static func parent(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }

    private struct Item {
        var name: String
        var tag: String
        var isFolder: Bool
    }

    /// A folder's ETag with what's in it. `nil` when it isn't there.
    private func children(of path: String) async throws -> (tag: String, items: [Item])? {
        let request = WebRequest(method: "PROPFIND", url: try await url(path), headers: ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"],
                                 body: Data(#"<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/><d:resourcetype/></d:prop></d:propfind>"#.utf8))
        let response = try await session.send(request)
        if response.status == 404 { return nil }
        guard let items = DAVItems.read(try check(response).body), let own = items.first, let tag = own.tag else { throw Self.unreadable }
        // The folder itself comes first.
        return (tag, items.dropFirst().compactMap { item in item.tag.map { Item(name: item.name, tag: $0, isFolder: item.isFolder) } })
    }

    func makeFolder(_ listing: ServiceListing) async throws -> ServiceListing {
        try await make("")
        var next = listing
        next.folders = [.init(id: "")]
        return next
    }

    /// Does nothing when the folder is there. Throws ``ServiceError/notFound``
    /// when the one around it isn't.
    private func make(_ path: String) async throws {
        let response = try await session.send(WebRequest(method: "MKCOL", url: try await url(path)))
        if response.status == 409 { throw ServiceError.notFound }
        if response.status != 405 { _ = try check(response) }
    }

    // MARK: Files

    func save(_ name: String, _ data: Data, _ listing: ServiceListing) async throws -> String {
        let path = Self.path(name)
        let request = WebRequest(method: "PUT", url: try await url(path), headers: ["If-None-Match": "*", "Content-Type": "application/octet-stream"], body: data)
        var response = try await session.send(request)
        if [404, 409].contains(response.status) {
            // Not the app's own folder. If that's gone, the person has to say
            // whether to go on.
            if path.hasPrefix(Self.blobs) { try await make(Self.blobs) }
            try await make(Self.parent(path))
            response = try await session.send(request)
            if response.status == 409 { throw ServiceError.notFound }
        }
        _ = try check(response)
        return path
    }

    func fetch(_ name: String, _ ids: Set<String>, _ listing: ServiceListing) async throws -> Data {
        try check(try await session.send(WebRequest(url: try await url(Self.path(name))))).body
    }

    func delete(_ name: String, _ ids: Set<String>, _ listing: ServiceListing) async throws {
        // The server's trash would take the room again.
        _ = try check(try await session.send(WebRequest(method: "DELETE", url: try await url(Self.path(name)), headers: ["X-NC-Skip-Trashbin": "true"])))
    }

    func roomLeft() async throws -> Int64? {
        let request = WebRequest(method: "PROPFIND", url: try WebForm.url(try await home() + "/"), headers: ["Depth": "0", "Content-Type": "application/xml; charset=utf-8"],
                                 body: Data(#"<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:quota-available-bytes/></d:prop></d:propfind>"#.utf8))
        guard let room = DAVItems.read(try check(try await session.send(request)).body)?.first?.room, room >= 0 else { return nil }
        return room
    }

    /// Deletes this device's own password on the server.
    func signOut() async {
        guard let server = try? await session.current().server, let url = try? WebForm.url(server + "/ocs/v2.php/core/apppassword") else { return }
        _ = try? await session.send(WebRequest(method: "DELETE", url: url, headers: ["OCS-APIRequest": "true"]))
    }

    private static let unreadable = ServiceError.unavailable("Nextcloud gave an answer that can’t be read")

    private func check(_ response: WebResponse) throws -> WebResponse {
        switch response.status {
        case 200..<300: return response
        case 404: throw ServiceError.notFound
        case 412: throw ServiceError.exists
        case 507: throw ServiceError.full
        case 413: throw ServiceError.unavailable("Your Nextcloud server doesn’t take files of this size")
        case 423: throw ServiceError.unavailable("Nextcloud is busy")
        default: throw ServiceError.unavailable("Your Nextcloud server can’t be used right now (\(response.status))")
        }
    }
}

/// Reads what a WebDAV server answers to PROPFIND.
private final class DAVItems: NSObject, XMLParserDelegate {
    struct Item {
        var name = ""
        var tag: String?
        var isFolder = false
        var room: Int64?
    }

    private var items: [Item] = []
    private var text = ""

    static func read(_ data: Data) -> [Item]? {
        let reader = DAVItems(), parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        return parser.parse() ? reader.items : nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        text = ""
        guard namespaceURI == "DAV:" else { return }
        if name == "response" { items.append(Item()) }
        if name == "collection", !items.isEmpty { items[items.count - 1].isFolder = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard namespaceURI == "DAV:", !items.isEmpty else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href": items[items.count - 1].name = value.split(separator: "/").last?.removingPercentEncoding ?? ""
        case "getetag": if !value.isEmpty { items[items.count - 1].tag = value }
        case "quota-available-bytes": items[items.count - 1].room = Int64(value)
        default: break
        }
    }
}
