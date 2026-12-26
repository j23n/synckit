import Foundation

/// Files in a folder that the app made in the person's Google Drive. With the
/// scope `drive.file`, Google shows the app only files that it made itself.
///
/// The folder is found by a property that only this app sees, so the person may
/// rename or move it. Two devices that begin at the same time may each make one.
/// Then both count.
struct GoogleDriveService: StorageService {
    let session: ServiceSession
    /// Such as `LocalMusic Sync`.
    let folderName: String

    private static let files = "https://www.googleapis.com/drive/v3/files", folderType = "application/vnd.google-apps.folder", mark = "synckit"

    private struct File: Decodable {
        var id: String
        var name: String?
        var mimeType: String?
        var trashed: Bool?
        var parents: [String]?
        var appProperties: [String: String]?
    }
    private struct Files: Decodable {
        var files: [File]
        var nextPageToken: String?
    }
    private struct Changes: Decodable {
        struct Change: Decodable {
            var fileId: String?
            var removed: Bool?
            var file: File?
        }
        var changes: [Change]
        var nextPageToken: String?
        var newStartPageToken: String?
    }

    // MARK: The list

    func advance(_ listing: ServiceListing, now: Date) async throws -> (listing: ServiceListing, hasMore: Bool) {
        var next = listing
        switch listing.cursor {
        case nil:
            let folders = try await liveFolders(listing)
            guard !folders.isEmpty else {
                guard listing.folders.isEmpty else { throw ServiceError.cleared }
                next.removeAll()
                return (next, false)
            }
            next.folders = folders.map { .init(id: $0) }
            next.removeAll()
            struct Start: Decodable { var startPageToken: String }
            // First, so that nothing falls in between.
            next.cursor = .page(nil, then: try await read(Start.self, "https://www.googleapis.com/drive/v3/changes/startPageToken").startPageToken)
            return (next, true)

        case .page(let page, let then):
            let inside = listing.folders.map { "\(Self.quote($0.id)) in parents" }.joined(separator: " or ")
            var query = [("q", "trashed=false and mimeType!=\(Self.quote(Self.folderType)) and (\(inside))"), ("pageSize", "1000"), ("fields", "nextPageToken,files(id,name)")]
            if let page { query.append(("pageToken", page)) }
            let answer = try await read(Files.self, Self.files, query, isPage: page != nil)
            for file in answer.files { if let name = file.name.flatMap(ServiceFileName.object) { next.add(file.id, name) } }
            if let page = answer.nextPageToken { next.cursor = .page(page, then: then) } else { next.cursor = then.map { .changes($0) } }
            return (next, true)

        case .changes(let token):
            let answer = try await read(Changes.self, "https://www.googleapis.com/drive/v3/changes", [
                ("pageToken", token), ("pageSize", "1000"), ("spaces", "drive"), ("includeRemoved", "true"),
                ("fields", "nextPageToken,newStartPageToken,changes(fileId,removed,file(id,name,mimeType,trashed,parents,appProperties))"),
            ], isPage: true)
            let folders = Set(listing.folders.map(\.id))
            for change in answer.changes {
                guard let id = change.fileId ?? change.file?.id else { continue }
                let file = change.removed == true || change.file?.trashed == true ? nil : change.file
                if folders.contains(id) {
                    guard file == nil else { continue }
                    // Files of a folder in the trash aren't named one by one.
                    return (try await relist(listing), true)
                }
                if let file, isFolder(file) { return (try await relist(listing), true) }
                if let file, let name = file.name.flatMap(ServiceFileName.object), file.mimeType != Self.folderType, !folders.isDisjoint(with: file.parents ?? []) {
                    next.add(id, name)
                } else { next.remove(id) }
            }
            guard let token = answer.nextPageToken ?? answer.newStartPageToken else { throw ServiceError.listExpired }
            next.cursor = .changes(token)
            return (next, answer.nextPageToken != nil)
        }
    }

    /// Starts the list again with the folders that are there now.
    private func relist(_ listing: ServiceListing) async throws -> ServiceListing {
        guard try await !liveFolders(listing).isEmpty else { throw ServiceError.cleared }
        var next = listing
        next.cursor = nil
        return next
    }

    private func isFolder(_ file: File) -> Bool { file.mimeType == Self.folderType && file.appProperties?[Self.mark] == folderName }

    /// The oldest first.
    private func findFolders() async throws -> [String] {
        let query = "trashed=false and mimeType=\(Self.quote(Self.folderType)) and appProperties has { key=\(Self.quote(Self.mark)) and value=\(Self.quote(folderName)) }"
        return try await read(Files.self, Self.files, [("q", query), ("orderBy", "createdTime"), ("pageSize", "100"), ("fields", "files(id)")]).files.map(\.id)
    }

    /// The search may not show a folder that was made a moment ago, so the ones
    /// that the list knows are asked for by their IDs.
    private func liveFolders(_ listing: ServiceListing) async throws -> [String] {
        var result = try await findFolders()
        for folder in listing.folders where !result.contains(folder.id) {
            do {
                if try await read(File.self, Self.files + "/" + WebForm.escape(folder.id), [("fields", "id,trashed")]).trashed != true { result.append(folder.id) }
            } catch ServiceError.notFound {}
        }
        return result
    }

    func makeFolder(_ listing: ServiceListing) async throws -> ServiceListing {
        var next = listing
        next.folders = try await findFolders().map { .init(id: $0) }
        guard next.folders.isEmpty else { return next }
        struct New: Encodable { var name, mimeType: String, appProperties: [String: String] }
        let new = New(name: folderName, mimeType: Self.folderType, appProperties: [Self.mark: folderName])
        let request = WebRequest(method: "POST", url: try WebForm.url(Self.files, [("fields", "id")]), headers: ["Content-Type": "application/json"], body: try JSONEncoder().encode(new))
        next.folders = [.init(id: try decode(File.self, try await send(request)).id)]
        return next
    }

    // MARK: Files

    func save(_ name: String, _ data: Data, _ listing: ServiceListing) async throws -> String {
        guard let folder = listing.folders.first?.id else { throw ServiceError.notFound }
        struct New: Encodable { var name: String, parents: [String] }
        let boundary = "synckit-" + UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body += try JSONEncoder().encode(New(name: ServiceFileName.file(name), parents: [folder]))
        body += Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
        body += data
        body += Data("\r\n--\(boundary)--\r\n".utf8)
        let url = try WebForm.url("https://www.googleapis.com/upload/drive/v3/files", [("uploadType", "multipart"), ("fields", "id")])
        return try decode(File.self, try await send(WebRequest(method: "POST", url: url, headers: ["Content-Type": "multipart/related; boundary=\(boundary)"], body: body))).id
    }

    func fetch(_ name: String, _ ids: Set<String>, _ listing: ServiceListing) async throws -> Data {
        for id in ids.isEmpty ? try await find(name, listing) : ids.sorted() {
            do { return try await send(WebRequest(url: try WebForm.url(Self.files + "/" + WebForm.escape(id), [("alt", "media")]))).body } catch ServiceError.notFound {}
        }
        throw ServiceError.notFound
    }

    func delete(_ name: String, _ ids: Set<String>, _ listing: ServiceListing) async throws {
        for id in ids.isEmpty ? try await find(name, listing) : ids.sorted() {
            do { _ = try await send(WebRequest(method: "DELETE", url: try WebForm.url(Self.files + "/" + WebForm.escape(id)))) } catch ServiceError.notFound {}
        }
    }

    /// The files of a name that the list doesn't have.
    private func find(_ name: String, _ listing: ServiceListing) async throws -> [String] {
        guard !listing.folders.isEmpty else { return [] }
        let inside = listing.folders.map { "\(Self.quote($0.id)) in parents" }.joined(separator: " or ")
        let query = "trashed=false and name=\(Self.quote(ServiceFileName.file(name))) and (\(inside))"
        return try await read(Files.self, Self.files, [("q", query), ("fields", "files(id)")]).files.map(\.id)
    }

    func roomLeft() async throws -> Int64? {
        struct About: Decodable {
            struct Quota: Decodable { var limit, usage: String? }
            var storageQuota: Quota
        }
        let quota = try await read(About.self, "https://www.googleapis.com/drive/v3/about", [("fields", "storageQuota(limit,usage)")]).storageQuota
        guard let limit = quota.limit.flatMap(Int64.init), let usage = quota.usage.flatMap(Int64.init) else { return nil }
        return max(limit - usage, 0)
    }

    /// Google can only take the access away from all of the person's devices.
    func signOut() async {}

    // MARK: Requests

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    /// - Parameter isPage: whether an answer that the request is wrong means
    ///   that its token is too old.
    private func read<T: Decodable>(_ type: T.Type, _ url: String, _ query: [(String, String)] = [], isPage: Bool = false) async throws -> T {
        let response = try await session.send(WebRequest(url: try WebForm.url(url, query)))
        if isPage, [400, 404, 410].contains(response.status) { throw ServiceError.listExpired }
        return try decode(type, try check(response))
    }

    private func send(_ request: WebRequest) async throws -> WebResponse { try check(try await session.send(request)) }

    private func decode<T: Decodable>(_ type: T.Type, _ response: WebResponse) throws -> T {
        do { return try JSONDecoder().decode(type, from: response.body) } catch { throw ServiceError.unavailable("Google Drive gave an answer that can’t be read") }
    }

    private func check(_ response: WebResponse) throws -> WebResponse {
        if response.isFine { return response }
        struct Failure: Decodable {
            struct Error: Decodable {
                struct Reason: Decodable { var reason: String? }
                var message: String?
                var errors: [Reason]?
            }
            var error: Error
        }
        let failure = (try? JSONDecoder().decode(Failure.self, from: response.body))?.error
        let reasons = Set((failure?.errors ?? []).compactMap(\.reason))
        if reasons.contains("storageQuotaExceeded") { throw ServiceError.full }
        // The person didn't let the app keep files, or took that away.
        if !reasons.isDisjoint(with: ["insufficientPermissions", "insufficientScopes", "authError"]) { throw ServiceError.signedOut }
        if response.status == 404 { throw ServiceError.notFound }
        throw ServiceError.unavailable(failure?.message ?? "Google Drive can’t be used right now (\(response.status))")
    }
}
