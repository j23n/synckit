import Foundation
import Testing
@testable import SyncKit

// Tests/SyncKitUITests has a link to this file.

/// A storage service in memory. It answers the requests that SyncKit sends, as
/// the real one's documentation says.
class FakeService: WebTransport, @unchecked Sendable {
    fileprivate let lock = NSRecursiveLock()
    fileprivate var number = 0
    /// Access tokens or passwords that count.
    fileprivate(set) var valid: Set<String> = []
    private(set) var requests: [WebRequest] = []
    private var next: [@Sendable (WebRequest) throws -> WebResponse?] = []
    var room: Int64? { get { lock.withLock { limit } } set { lock.withLock { limit = newValue } } }
    private var limit: Int64?

    /// Something else happens to the next request that it isn't `nil` for.
    func once(_ answer: @escaping @Sendable (WebRequest) throws -> WebResponse?) { lock.withLock { next.append(answer) } }
    func forgetRequests() { lock.withLock { requests = [] } }
    /// Ends every access token or password.
    func endAccess() { lock.withLock { valid = [] } }

    func send(_ request: WebRequest) async throws -> WebResponse {
        try lock.withLock {
            requests.append(request)
            for (index, answer) in next.enumerated() {
                do {
                    guard let response = try answer(request) else { continue }
                    next.remove(at: index)
                    return response
                } catch {
                    next.remove(at: index)
                    throw error
                }
            }
            return try answer(request)
        }
    }

    func answer(_ request: WebRequest) throws -> WebResponse { WebResponse(status: 501) }

    /// The files here are Anna's. Everybody else has their own.
    private var others: [String: FakeService] = [:]
    private var isAnothers = false
    /// Answers from the files of another person. `nil` for Anna.
    fileprivate func answer(_ request: WebRequest, as person: String, with secret: String, _ make: () -> FakeService) throws -> WebResponse? {
        guard person != "anna", !isAnothers else { return nil }
        let other = others[person] ?? make()
        others[person] = other
        (other.isAnothers, other.room) = (true, room)
        other.valid.insert(secret)
        return try other.answer(request)
    }

    fileprivate func new(_ prefix: String) -> String {
        number += 1
        return "\(prefix)\(number)"
    }

    static func json(_ value: Any, _ status: Int = 200) -> WebResponse {
        WebResponse(status: status, headers: ["content-type": "application/json"], body: (try? JSONSerialization.data(withJSONObject: value)) ?? Data())
    }

    static func form(_ request: WebRequest) -> [String: String] { fields(String(decoding: request.body ?? Data(), as: UTF8.self)) }
    static func query(_ request: WebRequest) -> [String: String] { fields(URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? "") }
    private static func fields(_ text: String) -> [String: String] {
        Dictionary(text.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }) { $1 }
    }
    static func path(_ request: WebRequest) -> String { URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.path ?? "" }
}

/// Google's and Microsoft's sign-in.
class FakeOAuthService: FakeService, @unchecked Sendable {
    /// Refresh tokens that count, with whose they are.
    private(set) var refreshTokens: [String: String] = [:]
    /// Whose access tokens they are.
    private var owners: [String: String] = [:]
    var rotates = false
    /// What the person lets the app do. `nil` for all that it asks.
    var grants: String?
    fileprivate var tokenPath: String { "" }

    func endSignIn() { lock.withLock { (refreshTokens, valid) = ([:], []) } }

    /// Credentials as after a sign-in.
    func signedIn(_ kind: ServiceKind, _ person: String = "anna") -> ServiceCredentials {
        lock.withLock {
            let refresh = new("refresh"), access = new("access")
            refreshTokens[refresh] = person
            valid.insert(access)
            owners[access] = person
            return ServiceCredentials(kind: kind, accountID: person, accountName: person + "@example.org", refreshToken: refresh, accessToken: access, expiresAt: .distantFuture)
        }
    }

    fileprivate func tokens(_ request: WebRequest) -> WebResponse {
        let form = Self.form(request)
        var answer: [String: Any] = ["token_type": "Bearer", "expires_in": 3600]
        let person: String
        if form["grant_type"] == "authorization_code" {
            // The code says who it is.
            person = form["code"] ?? ""
            let refresh = new("refresh")
            refreshTokens[refresh] = person
            answer["refresh_token"] = refresh
            answer["scope"] = grants ?? "openid https://www.googleapis.com/auth/drive.file https://graph.microsoft.com/Files.ReadWrite.AppFolder"
            let claims = (try? JSONSerialization.data(withJSONObject: ["sub": person, "email": person + "@example.org"])) ?? Data()
            answer["id_token"] = "e30." + claims.base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_") + ".sig"
        } else {
            guard let old = form["refresh_token"], let owner = refreshTokens[old] else { return Self.json(["error": "invalid_grant"], 400) }
            person = owner
            if rotates {
                refreshTokens[old] = nil
                let refresh = new("refresh")
                refreshTokens[refresh] = person
                answer["refresh_token"] = refresh
            }
        }
        let access = new("access")
        valid.insert(access)
        owners[access] = person
        answer["access_token"] = access
        return Self.json(answer)
    }

    fileprivate func answerOthers(_ request: WebRequest, _ make: () -> FakeService) throws -> WebResponse? {
        let token = String((request.headers["Authorization"] ?? "").dropFirst("Bearer ".count))
        return try owners[token].flatMap { try answer(request, as: $0, with: token, make) }
    }

    fileprivate func isAllowed(_ request: WebRequest) -> Bool { request.headers["Authorization"].map { valid.contains(String($0.dropFirst("Bearer ".count))) } ?? false }
}

final class FakeGoogle: FakeOAuthService, @unchecked Sendable {
    struct File {
        var id: String, name: String, mimeType: String, parents: [String], properties: [String: String], data: Data, isTrashed = false
        var isFolder: Bool { mimeType.hasSuffix("folder") }
    }
    private(set) var files: [String: File] = [:]
    private var order: [String] = []
    private var history: [String] = []
    var pageSize = 4
    /// Whether a search finds what was just made.
    var isSearchLate = false
    private var oldest = 0

    var folders: [File] { lock.withLock { order.compactMap { files[$0] }.filter { $0.isFolder && !$0.isTrashed } } }
    func forgetChanges() { lock.withLock { oldest = history.count + 1; history.append("nothing") } }
    func trash(_ id: String, _ isTrashed: Bool = true) { lock.withLock { files[id]?.isTrashed = isTrashed; history.append(id) } }
    func put(_ name: String, in folder: String, _ data: Data = Data([1])) { lock.withLock { add(File(id: new("file"), name: name, mimeType: "application/octet-stream", parents: [folder], properties: [:], data: data)) } }
    @discardableResult func putFolder(_ mark: String) -> String {
        lock.withLock {
            let id = new("folder")
            add(File(id: id, name: mark, mimeType: "application/vnd.google-apps.folder", parents: [], properties: ["synckit": mark], data: Data()))
            return id
        }
    }

    private func add(_ file: File) {
        files[file.id] = file
        order.append(file.id)
        history.append(file.id)
    }

    private func isInTrash(_ file: File) -> Bool { file.isTrashed || file.parents.contains { files[$0]?.isTrashed == true } }

    override func answer(_ request: WebRequest) throws -> WebResponse {
        let path = Self.path(request), query = Self.query(request)
        if path == "/token" { return tokens(request) }
        guard isAllowed(request) else { return Self.json(["error": ["message": "Invalid Credentials", "errors": [["reason": "authError"]]]], 401) }
        if let answer = try answerOthers(request, FakeGoogle.init) { return answer }
        let missing = Self.json(["error": ["message": "File not found", "errors": [["reason": "notFound"]]]], 404)
        switch (request.method, path) {
        case ("GET", "/drive/v3/files"):
            let q = query["q"] ?? "", start = query["pageToken"].flatMap(Int.init) ?? 0
            let found = isSearchLate ? [] : order.compactMap { files[$0] }.filter { matches($0, q) }
            let page = found.dropFirst(start).prefix(pageSize)
            var answer: [String: Any] = ["files": page.map { ["id": $0.id, "name": $0.name] }]
            if start + pageSize < found.count { answer["nextPageToken"] = String(start + pageSize) }
            return Self.json(answer)
        case ("GET", "/drive/v3/changes/startPageToken"): return Self.json(["startPageToken": String(history.count)])
        case ("GET", "/drive/v3/changes"):
            guard let start = query["pageToken"].flatMap(Int.init), start >= oldest else { return Self.json(["error": ["message": "Invalid Value"]], 400) }
            let end = min(start + pageSize, history.count)
            // The last change of each, as it is now.
            let changed = (start..<end).filter { !history[($0 + 1)..<end].contains(history[$0]) }.map { history[$0] }
            var answer: [String: Any] = ["changes": changed.map { id -> [String: Any] in
                guard let file = files[id] else { return ["fileId": id, "removed": true] }
                return ["fileId": id, "removed": false, "file": ["id": id, "name": file.name, "mimeType": file.mimeType, "trashed": isInTrash(file), "parents": file.parents, "appProperties": file.properties] as [String: Any]]
            }]
            answer[end < history.count ? "nextPageToken" : "newStartPageToken"] = String(end)
            return Self.json(answer)
        case ("GET", "/drive/v3/about"):
            return Self.json(["storageQuota": room.map { ["limit": String($0 + 100), "usage": "100"] } ?? ["usage": "100"]])
        case ("POST", "/drive/v3/files"):
            guard let new = try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any], let name = new["name"] as? String, let type = new["mimeType"] as? String else { return Self.json([:], 400) }
            let id = self.new("folder")
            add(File(id: id, name: name, mimeType: type, parents: [], properties: new["appProperties"] as? [String: String] ?? [:], data: Data()))
            return Self.json(["id": id])
        case ("POST", "/upload/drive/v3/files"):
            guard query["uploadType"] == "multipart", let (info, data) = Self.parts(request), let name = info["name"] as? String, let parents = info["parents"] as? [String] else { return Self.json([:], 400) }
            guard parents.allSatisfy({ files[$0] != nil }) else { return missing }
            if let room, room < data.count { return Self.json(["error": ["message": "Full", "errors": [["reason": "storageQuotaExceeded"]]]], 403) }
            let id = self.new("file")
            add(File(id: id, name: name, mimeType: "application/octet-stream", parents: parents, properties: [:], data: data))
            return Self.json(["id": id])
        default:
            let id = String(path.split(separator: "/").last ?? "")
            guard let file = files[id] else { return missing }
            if request.method == "DELETE" {
                files[id] = nil
                order.removeAll { $0 == id }
                history.append(id)
                return WebResponse(status: 204)
            }
            return query["alt"] == "media" ? WebResponse(status: 200, body: file.data) : Self.json(["id": id, "trashed": isInTrash(file)])
        }
    }

    private func matches(_ file: File, _ q: String) -> Bool {
        if q.contains("trashed=false"), isInTrash(file) { return false }
        if q.contains("mimeType!='application/vnd.google-apps.folder'"), file.isFolder { return false }
        if q.contains("mimeType='application/vnd.google-apps.folder'"), !file.isFolder { return false }
        if q.contains("appProperties has"), !file.properties.contains(where: { q.contains("{ key='\($0)' and value='\($1)' }") }) { return false }
        if q.contains("name='"), !q.contains("name='\(file.name)'") { return false }
        if q.contains(" in parents"), !file.parents.contains(where: { q.contains("'\($0)' in parents") }) { return false }
        return true
    }

    private static func parts(_ request: WebRequest) -> ([String: Any], Data)? {
        guard let boundary = request.headers["Content-Type"]?.components(separatedBy: "boundary=").last, let body = request.body else { return nil }
        let line = Data("--\(boundary)".utf8), gap = Data("\r\n\r\n".utf8)
        guard let first = body.range(of: line), let second = body.range(of: line, in: first.upperBound..<body.endIndex), let last = body.range(of: Data("--\(boundary)--".utf8)),
              let one = body.range(of: gap, in: first.upperBound..<second.lowerBound), let two = body.range(of: gap, in: second.upperBound..<last.lowerBound),
              let info = try? JSONSerialization.jsonObject(with: body[one.upperBound..<(second.lowerBound - 2)]) as? [String: Any] else { return nil }
        return (info, Data(body[two.upperBound..<(last.lowerBound - 2)]))
    }
}

final class FakeMicrosoft: FakeOAuthService, @unchecked Sendable {
    private struct Item {
        var id: String, path: String, data: Data?
        var name: String { String(path.split(separator: "/").last ?? "") }
    }
    /// By their path below the app's folder.
    private var items: [String: Item] = [:]
    private var history: [(id: String, item: Item?)] = []
    private var downloads: [String: Data] = [:]
    var pageSize = 4
    /// As some OneDrives for work may be.
    var canTellChanges = true
    /// Links to changes from before the last time that they were forgotten end.
    private var age = 0
    private let api = "https://graph.microsoft.com/v1.0/me/drive"

    var paths: [String] { lock.withLock { items.values.filter { $0.data != nil }.map(\.path).sorted() } }
    func forgetChanges() { lock.withLock { age += 1 } }
    func remove(_ path: String) {
        lock.withLock {
            for item in items.values.filter({ $0.path == path || $0.path.hasPrefix(path + "/") }).sorted(by: { $0.path > $1.path }) {
                items[item.path] = nil
                history.append((item.id, nil))
            }
        }
    }

    private func make(_ path: String, _ data: Data?) -> Item {
        let item = Item(id: new("item"), path: path, data: data)
        items[path] = item
        history.append((item.id, item))
        return item
    }

    private func describe(_ item: Item) -> [String: Any] {
        ["id": item.id, "name": item.name, item.data == nil ? "folder" : "file": [String: Any](), "size": item.data?.count ?? 0]
    }

    override func answer(_ request: WebRequest) throws -> WebResponse {
        let query = Self.query(request)
        if request.url.host == "login.microsoftonline.com" { return tokens(request) }
        if request.url.host == "download.example.org" {
            // A token here would have gone to a stranger.
            guard request.headers["Authorization"] == nil, let data = downloads[request.url.lastPathComponent] else { return WebResponse(status: 401) }
            return WebResponse(status: 200, body: data)
        }
        guard isAllowed(request) else { return Self.json(["error": ["code": "InvalidAuthenticationToken"]], 401) }
        let missing = Self.json(["error": ["code": "itemNotFound", "message": "Item not found"]], 404)
        let path = String(Self.path(request).dropFirst("/v1.0/me/drive".count))
        if path.isEmpty { return Self.json(["quota": ["remaining": room ?? 1_000_000]]) }
        if path == "/changes" {
            guard query["age"] == String(age) else { return Self.json(["error": ["code": "resyncRequired"]], 410) }
            return changes(from: Int(query["token"] ?? "") ?? 0)
        }
        if path == "/special/approot/children" {
            let new = try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any] ?? [:]
            guard let name = new["name"] as? String, new["@microsoft.graph.conflictBehavior"] as? String == "fail" else { return Self.json([:], 400) }
            return items[name] == nil ? Self.json(describe(make(name, nil)), 201) : Self.json(["error": ["code": "nameAlreadyExists"]], 409)
        }
        guard path.hasPrefix("/special/approot:/") else { return Self.json([:], 400) }
        let parts = path.dropFirst("/special/approot:/".count).components(separatedBy: ":/"), target = parts[0]
        switch (request.method, parts.count > 1 ? parts[1] : "") {
        case ("GET", ""): return items[target].map { Self.json(describe($0)) } ?? missing
        case ("GET", "children"):
            guard items[target] != nil else { return missing }
            let found = items.values.filter { $0.path.hasPrefix(target + "/") && !$0.path.dropFirst(target.count + 1).contains("/") }.sorted { $0.path < $1.path }, start = Int(query["skip"] ?? "") ?? 0
            var answer: [String: Any] = ["value": found.dropFirst(start).prefix(pageSize).map(describe)]
            if start + pageSize < found.count { answer["@odata.nextLink"] = "\(api)/special/approot:/\(WebForm.escape(target).replacingOccurrences(of: "%2F", with: "/")):/children?skip=\(start + pageSize)" }
            return Self.json(answer)
        case ("GET", "delta"):
            guard canTellChanges else { return Self.json(["error": ["code": "accessDenied"]], 403) }
            return items[target] == nil ? missing : changes(from: 0)
        case ("GET", "content"):
            guard let data = items[target]?.data else { return missing }
            let name = new("download")
            downloads[name] = data
            return WebResponse(status: 302, headers: ["location": "https://download.example.org/\(name)"])
        case ("PUT", "content"):
            let data = request.body ?? Data()
            if let room, room < data.count { return Self.json(["error": ["code": "quotaLimitReached"]], 507) }
            guard query["@microsoft.graph.conflictBehavior"] == "fail" else { return Self.json([:], 400) }
            guard items[target] == nil else { return Self.json(["error": ["code": "nameAlreadyExists"]], 409) }
            var folder = ""
            for part in target.split(separator: "/").dropLast() {
                folder += (folder.isEmpty ? "" : "/") + part
                if items[folder] == nil { _ = make(folder, nil) }
            }
            return Self.json(describe(make(target, data)), 201)
        case ("DELETE", ""):
            guard items[target] != nil else { return missing }
            remove(target)
            return WebResponse(status: 204)
        default: return Self.json([:], 400)
        }
    }

    private func changes(from start: Int) -> WebResponse {
        let end = min(start + pageSize, history.count)
        // Without the name of what's gone, as OneDrive for work does it.
        var answer: [String: Any] = ["value": history[min(start, end)..<end].compactMap { change -> [String: Any]? in
            change.item.map(describe) ?? ["id": change.id, "deleted": ["state": "deleted"]]
        }]
        // A start only shows what's there, but it's the same in the end.
        answer[end < history.count ? "@odata.nextLink" : "@odata.deltaLink"] = "\(api)/changes?age=\(age)&token=\(end)"
        return Self.json(answer)
    }
}

final class FakeNextcloud: FakeService, @unchecked Sendable {
    /// By their path below the person's files. `nil` for a folder.
    private var files: [String: Data?] = ["": nil]
    private var tags: [String: Int] = ["": 0]
    /// Tries to sign in, and whom the person signed in as.
    private var tries: [String: String?] = [:]
    var isInstalled = true

    var paths: [String] { lock.withLock { files.filter { $0.value != nil }.keys.sorted() } }
    func remove(_ path: String) {
        lock.withLock {
            for file in files.keys where file == path || file.hasPrefix(path + "/") { (files[file], tags[file]) = (nil, nil) }
            touch(path)
        }
    }

    func signedIn(_ person: String = "anna") -> ServiceCredentials {
        lock.withLock {
            let password = new("password")
            valid.insert(password)
            let name = person + "@cloud.example.org"
            return ServiceCredentials(kind: .nextcloud, accountID: name, accountName: name, server: "https://cloud.example.org", login: person, user: person, password: password)
        }
    }

    /// The person signs in on the page.
    func finishSignIn(as person: String) { lock.withLock { for token in tries.keys { tries[token] = .some(person) } } }

    /// Its folders get another ETag, all the way up.
    private func touch(_ path: String) {
        var parts = path.split(separator: "/").map(String.init)
        while !parts.isEmpty {
            parts.removeLast()
            let folder = parts.joined(separator: "/")
            if files.keys.contains(folder) { tags[folder] = (tags[folder] ?? 0) + 1 }
        }
    }

    override func answer(_ request: WebRequest) throws -> WebResponse {
        let path = Self.path(request)
        guard request.url.host == "cloud.example.org" else {
            return request.url.host == "example.org" ? WebResponse(status: 301, headers: ["location": "https://cloud.example.org/status.php"]) : WebResponse(status: 404)
        }
        switch path {
        case "/status.php": return isInstalled ? Self.json(["installed": true, "maintenance": false]) : WebResponse(status: 200, body: Data("<html>".utf8))
        case "/index.php/login/v2":
            let token = new("try")
            tries[token] = .some(nil)
            // It doesn't know about the encryption in front of it.
            return Self.json(["poll": ["token": token, "endpoint": "http://cloud.example.org/index.php/login/v2/poll"], "login": "http://cloud.example.org/index.php/login/v2/flow/\(token)"])
        case "/index.php/login/v2/poll":
            guard let token = Self.form(request)["token"], let person = tries[token] ?? nil else { return Self.json([], 404) }
            tries[token] = nil
            let password = new("password")
            valid.insert(password)
            return Self.json(["server": "http://cloud.example.org", "loginName": person + "@mail.example", "appPassword": password])
        default: break
        }
        let given = request.headers["Authorization"].flatMap { Data(base64Encoded: String($0.dropFirst("Basic ".count))) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let person = given.prefix { $0 != ":" && $0 != "@" }
        guard let password = given.split(separator: ":").last, valid.contains(String(password)) else { return WebResponse(status: 401) }
        if path == "/ocs/v2.php/cloud/user" { return Self.json(["ocs": ["data": ["id": String(person)]]]) }
        if path == "/ocs/v2.php/core/apppassword", request.method == "DELETE" {
            valid.remove(String(password))
            return Self.json([:])
        }
        if let answer = try answer(request, as: String(person), with: String(password), FakeNextcloud.init) { return answer }
        let home = "/remote.php/dav/files/\(person)"
        guard path.hasPrefix(home) else { return WebResponse(status: 404) }
        let file = path.dropFirst(home.count).split(separator: "/").joined(separator: "/"), parent = file.split(separator: "/").dropLast().joined(separator: "/")
        switch request.method {
        case "PROPFIND":
            guard let content = files[file] else { return WebResponse(status: 404) }
            let inside = request.headers["Depth"] == "0" || content != nil ? [] : files.keys.filter { !$0.isEmpty && $0 != file && $0.split(separator: "/").dropLast().joined(separator: "/") == file }.sorted()
            let list = ([file] + inside).map { item in
                let isFolder = files[item] == .some(nil), tag = tags[item] ?? 0
                return "<d:response><d:href>\(home)/\(WebForm.escape(item).replacingOccurrences(of: "%2F", with: "/"))\(isFolder ? "/" : "")</d:href><d:propstat><d:prop><d:getetag>&quot;\(item.count)-\(tag)&quot;</d:getetag><d:resourcetype>\(isFolder ? "<d:collection/>" : "")</d:resourcetype><d:quota-available-bytes>\(room ?? -3)</d:quota-available-bytes></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }.joined()
            return WebResponse(status: 207, body: Data(#"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">\#(list)</d:multistatus>"#.utf8))
        case "MKCOL":
            if files.keys.contains(file) { return WebResponse(status: 405) }
            guard files.keys.contains(parent) else { return WebResponse(status: 409) }
            files[file] = .some(nil)
        case "PUT":
            guard files.keys.contains(parent) else { return WebResponse(status: 409) }
            if files.keys.contains(file), request.headers["If-None-Match"] == "*" { return WebResponse(status: 412) }
            let data = request.body ?? Data()
            if let room, room < data.count { return WebResponse(status: 507) }
            files[file] = data
        case "GET":
            guard let data = files[file] ?? nil else { return WebResponse(status: 404) }
            return WebResponse(status: 200, body: data)
        case "DELETE":
            guard files.keys.contains(file) else { return WebResponse(status: 404) }
            remove(file)
            return WebResponse(status: 204)
        default: return WebResponse(status: 405)
        }
        number += 1
        tags[file] = number
        touch(file)
        return WebResponse(status: 201)
    }
}

extension FakeService {
    func services(_ folder: URL, _ secrets: any SecretStore, clock: @escaping @Sendable () -> Date = { Date() }) -> SyncServices {
        var services = SyncServices(googleClientID: "123-abc.apps.googleusercontent.com", microsoftClientID: "id", microsoftRedirect: "msauth.org.example.app://auth", hasNextcloud: true,
                                    folder: folder, secrets: secrets, deviceName: "Notes (Mac)", transport: self, clock: clock)
        (services.interval, services.signInInterval) = (0, .milliseconds(10))
        return services
    }

    /// The person deletes the app's folder.
    func removeFolder() {
        switch self {
        case let google as FakeGoogle: google.folders.forEach { google.trash($0.id) }
        case let microsoft as FakeMicrosoft: microsoft.remove("Notes Sync")
        default: (self as? FakeNextcloud)?.remove("Notes Sync")
        }
    }
}

/// A service's page, on which the person does what `answer` says.
struct FakePage: SignInPage {
    var answer: @Sendable (URL) async throws -> URL

    func open(_ url: URL, callbackScheme: String) async throws -> URL {
        let result = try await answer(url)
        #expect(result.scheme == callbackScheme)
        return result
    }

    /// Signs in to Google or Microsoft. The code is who it is.
    static func signsIn(as person: String) -> FakePage {
        FakePage { url in
            let query = FakeService.query(WebRequest(url: url))
            return try #require(URL(string: (query["redirect_uri"] ?? "") + "?code=\(person)&state=\(query["state"] ?? "")"))
        }
    }

    /// Signs in to Nextcloud, whose page stays open until the app closes it.
    static func signsIn(as person: String, to cloud: FakeNextcloud) -> FakePage {
        FakePage { _ in
            cloud.finishSignIn(as: person)
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
    }
}
