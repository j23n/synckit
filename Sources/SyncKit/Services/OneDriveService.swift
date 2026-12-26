import Foundation

/// Files in the app's own folder in the person's OneDrive, which Microsoft keeps
/// under `Apps`. With the scope `Files.ReadWrite.AppFolder`, the app reaches
/// nothing else.
///
/// Blobs are in a folder of their own, because there can be very many. A OneDrive
/// that can't say what changed in the app's folder is listed again each time, and
/// its blobs only now and then.
struct OneDriveService: StorageService {
    let session: ServiceSession
    /// Such as `LocalMusic Sync`.
    let folderName: String

    private static let host = "graph.microsoft.com", drive = "https://graph.microsoft.com/v1.0/me/drive"
    private static let main = "main", blobs = "blobs"
    /// For how many seconds a list of blobs counts, where changes can't be asked for.
    private static let blobsInterval: TimeInterval = 600
    /// Stands for a OneDrive that can't say what changed.
    private static let withoutChanges = ServiceListing.Cursor.page(nil, then: nil)

    private struct Item: Decodable {
        struct Facet: Decodable {}
        var id: String
        var name: String?
        var file: Facet?
        var folder: Facet?
        var deleted: Facet?
    }
    private struct Items: Decodable {
        var value: [Item]
        var next: String?
        var delta: String?
        enum CodingKeys: String, CodingKey { case value, next = "@odata.nextLink", delta = "@odata.deltaLink" }
    }

    private var root: String { Self.drive + "/special/approot:/" + WebForm.escape(folderName) }
    private static func folder(_ name: String) -> String { name.hasPrefix("blob/") ? blobs : main }
    private func path(_ name: String) -> String { "\(root)/\(Self.folder(name))/\(WebForm.escape(ServiceFileName.file(name)))" }

    // MARK: The list

    func advance(_ listing: ServiceListing, now: Date) async throws -> (listing: ServiceListing, hasMore: Bool) {
        if case .changes(let link)? = listing.cursor { return try await changes(listing, try await session.send(WebRequest(url: try Self.check(link)))) }
        guard let folder = try await findFolder() else {
            guard listing.folders.isEmpty else { throw ServiceError.cleared }
            var next = listing
            next.removeAll()
            return (next, false)
        }
        var next = listing
        if listing.folders.first?.id != folder {
            next.folders = [.init(id: folder)]
            next.listedAt = nil
        }
        if listing.cursor == nil {
            let first = try await session.send(WebRequest(url: try WebForm.url(root + ":/delta", [("$select", "id,name,file,folder,deleted"), ("$top", "1000")])))
            if ![400, 403, 405, 501].contains(first.status) {
                next.removeAll()
                return try await changes(next, first)
            }
            next.cursor = Self.withoutChanges
        }
        let listsBlobs = next.listedAt.map { !(0..<Self.blobsInterval).contains(now.timeIntervalSince($0)) } ?? true
        for (id, name) in next.files where listsBlobs || Self.folder(name) == Self.main { next.remove(id) }
        for child in listsBlobs ? [Self.main, Self.blobs] : [Self.main] {
            for item in try await children(of: child) { add(item, to: &next) }
        }
        if listsBlobs { next.listedAt = now }
        return (next, false)
    }

    private func changes(_ listing: ServiceListing, _ response: WebResponse) async throws -> (listing: ServiceListing, hasMore: Bool) {
        if [400, 404, 410].contains(response.status) { throw ServiceError.listExpired }
        let page = try decode(Items.self, try check(response))
        var next = listing
        for item in page.value {
            if item.deleted == nil { add(item, to: &next) } else {
                // Another one may be in its place already.
                if listing.folders.contains(where: { $0.id == item.id }) { throw ServiceError.listExpired }
                next.remove(item.id)
            }
        }
        guard let link = page.next ?? page.delta else { throw ServiceError.listExpired }
        next.cursor = .changes(link)
        return (next, page.next != nil)
    }

    private func add(_ item: Item, to listing: inout ServiceListing) {
        if item.folder == nil, let name = item.name.flatMap(ServiceFileName.object) { listing.add(item.id, name) } else { listing.remove(item.id) }
    }

    private func children(of folder: String) async throws -> [Item] {
        var result: [Item] = []
        var url: URL? = try WebForm.url("\(root)/\(folder):/children", [("$select", "id,name,file,folder"), ("$top", "1000")])
        while let page = url {
            let response = try await session.send(WebRequest(url: page))
            // Nothing was put in it yet.
            if response.status == 404 { break }
            let items = try decode(Items.self, try check(response))
            result += items.value
            url = try items.next.map(Self.check)
        }
        return result
    }

    /// The links in an answer get the account's token, so they have to lead to
    /// Microsoft.
    private static func check(_ link: String) throws -> URL {
        guard let url = URL(string: link), url.scheme == "https", url.host == host else { throw ServiceError.unavailable("OneDrive gave an answer that can’t be read") }
        return url
    }

    private func findFolder() async throws -> String? {
        do { return try decode(Item.self, try await send(WebRequest(url: try WebForm.url(root, [("$select", "id,name,folder")])))).id } catch ServiceError.notFound { return nil }
    }

    func makeFolder(_ listing: ServiceListing) async throws -> ServiceListing {
        struct New: Encodable {
            struct Facet: Encodable {}
            var name: String, folder = Facet(), conflict = "fail"
            enum CodingKeys: String, CodingKey { case name, folder, conflict = "@microsoft.graph.conflictBehavior" }
        }
        var next = listing
        let id: String
        do {
            let request = WebRequest(method: "POST", url: try WebForm.url(Self.drive + "/special/approot/children"), headers: ["Content-Type": "application/json"],
                                     body: try JSONEncoder().encode(New(name: folderName)))
            id = try decode(Item.self, try await send(request)).id
        } catch ServiceError.exists {
            guard let found = try await findFolder() else { throw ServiceError.unavailable("OneDrive changed meanwhile") }
            id = found
        }
        next.folders = [.init(id: id)]
        return next
    }

    // MARK: Files

    func save(_ name: String, _ data: Data, _ listing: ServiceListing) async throws -> String {
        // It makes the folder that the file goes into.
        let url = try WebForm.url(path(name) + ":/content", [("@microsoft.graph.conflictBehavior", "fail")])
        return try decode(Item.self, try await send(WebRequest(method: "PUT", url: url, headers: ["Content-Type": "application/octet-stream"], body: data))).id
    }

    func fetch(_ name: String, _ ids: Set<String>, _ listing: ServiceListing) async throws -> Data {
        let response = try await session.send(WebRequest(url: try WebForm.url(path(name) + ":/content")))
        guard [301, 302, 303, 307, 308].contains(response.status) else { return try check(response).body }
        // An address of its own for a few minutes. It must not get the token.
        guard let url = response.headers["location"].flatMap(URL.init), url.scheme == "https" else { throw ServiceError.unavailable("OneDrive gave an answer that can’t be read") }
        return try check(try await session.sendPlain(WebRequest(url: url))).body
    }

    func delete(_ name: String, _ ids: Set<String>, _ listing: ServiceListing) async throws {
        _ = try await send(WebRequest(method: "DELETE", url: try WebForm.url(path(name))))
    }

    func roomLeft() async throws -> Int64? {
        struct Drive: Decodable {
            struct Quota: Decodable { var remaining: Int64? }
            var quota: Quota?
        }
        let response = try await session.send(WebRequest(url: try WebForm.url(Self.drive, [("$select", "quota")])))
        // It may not be the app's business.
        guard response.isFine else { return nil }
        return (try? JSONDecoder().decode(Drive.self, from: response.body))?.quota?.remaining
    }

    /// Microsoft can only take the access away from all of the person's devices.
    func signOut() async {}

    // MARK: Requests

    private func send(_ request: WebRequest) async throws -> WebResponse { try check(try await session.send(request)) }

    private func decode<T: Decodable>(_ type: T.Type, _ response: WebResponse) throws -> T {
        do { return try JSONDecoder().decode(type, from: response.body) } catch { throw ServiceError.unavailable("OneDrive gave an answer that can’t be read") }
    }

    private func check(_ response: WebResponse) throws -> WebResponse {
        struct Failure: Decodable {
            struct Error: Decodable { var code, message: String? }
            var error: Error
        }
        if response.isFine { return response }
        let failure = (try? JSONDecoder().decode(Failure.self, from: response.body))?.error
        switch (response.status, failure?.code) {
        case (507, _), (_, "quotaLimitReached"), (_, "insufficientStorage"): throw ServiceError.full
        case (404, _): throw ServiceError.notFound
        case (409, _), (412, _): throw ServiceError.exists
        default: throw ServiceError.unavailable(failure?.message ?? "OneDrive can’t be used right now (\(response.status))")
        }
    }
}
