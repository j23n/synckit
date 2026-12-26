import Foundation

/// Signs in to a Nextcloud server on its own page, and gets a password that is
/// only for this device (Nextcloud's "Login flow v2").
struct NextcloudSignIn: Sendable {
    let transport: any WebTransport
    /// What the server calls the password in the person's settings, such as
    /// `LocalMusic (iPhone)`.
    let deviceName: String
    var interval: Duration = .seconds(2)

    /// How long a server keeps a try.
    private static let patience: Duration = .seconds(20 * 60)

    /// The address as it's used, or `nil`. A server without encryption would
    /// get the password in the clear.
    static func address(_ typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty, parts.user == nil else { return nil }
        (parts.scheme, parts.host, parts.query, parts.fragment) = ("https", host.lowercased(), nil, nil)
        // What the person may have copied from the browser.
        for page in ["/index.php", "/apps/", "/login", "/status.php"] { if let range = parts.path.range(of: page) { parts.path = String(parts.path[..<range.lowerBound]) } }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.string
    }

    /// The server's address, after what it redirects to.
    private func find(_ address: String) async throws -> String {
        var url = try WebForm.url(address + "/status.php")
        for _ in 0..<5 {
            let response = try await transport.sendPatiently(WebRequest(url: url, headers: ["Accept": "application/json"]), to: ServiceKind.nextcloud.name)
            if (300..<400).contains(response.status) {
                guard let next = response.headers["location"].flatMap({ URL(string: $0, relativeTo: url)?.absoluteURL }), next.scheme == "https" else { throw SignInError.noServer }
                url = next
                continue
            }
            struct Status: Decodable { var installed: Bool }
            guard response.isFine, (try? JSONDecoder().decode(Status.self, from: response.body))?.installed == true, let found = Self.address(url.absoluteString) else { break }
            return found
        }
        throw SignInError.noServer
    }

    private struct Begun: Decodable {
        struct Poll: Decodable { var token, endpoint: String }
        var poll: Poll
        var login: String
    }
    private struct Granted: Decodable { var server, loginName, appPassword: String }

    func signIn(_ typed: String, _ page: any SignInPage) async throws -> ServiceCredentials {
        guard let address = Self.address(typed) else { throw SignInError.badAddress }
        let server = try await find(address)
        let start = WebRequest(method: "POST", url: try WebForm.url(server + "/index.php/login/v2"), headers: ["User-Agent": deviceName, "Accept": "application/json"])
        let answer = try await transport.sendPatiently(start, to: ServiceKind.nextcloud.name)
        guard answer.isFine, let begun = try? JSONDecoder().decode(Begun.self, from: answer.body), let login = Self.secure(begun.login), let endpoint = Self.secure(begun.poll.endpoint) else {
            throw SignInError.failed(.nextcloud)
        }
        let granted = try await withThrowingTaskGroup(of: Granted?.self) { group in
            // The page never comes back, so it's closed once the server says
            // that the person is in. They may also close it themselves then,
            // so the server is asked a few times more.
            let closing = Closing()
            group.addTask {
                do { _ = try await page.open(login, callbackScheme: "nc") } catch is CancellationError { closing.isClosed = true }
                return nil
            }
            group.addTask { try await poll(endpoint, begun.poll.token, closing) }
            defer { group.cancelAll() }
            while let result = try await group.next() { if let result { return result } }
            throw SignInError.failed(.nextcloud)
        }
        guard let own = Self.secure(granted.server).flatMap({ Self.address($0.absoluteString) }) else { throw SignInError.failed(.nextcloud) }
        return try await credentials(own, granted)
    }

    /// Whether the person closed the page.
    private final class Closing: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isClosed: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    /// Behind a proxy, a server may not know that it's reached with encryption.
    private static func secure(_ text: String) -> URL? {
        guard var parts = URLComponents(string: text), parts.host != nil else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    private func poll(_ endpoint: URL, _ token: String, _ closing: Closing) async throws -> Granted {
        let end = ContinuousClock.now + Self.patience
        var triesLeft = 3
        while ContinuousClock.now < end {
            try await Task.sleep(for: interval)
            if closing.isClosed {
                guard triesLeft > 0 else { throw CancellationError() }
                triesLeft -= 1
            }
            let request = try WebForm.post(endpoint.absoluteString, [("token", token)])
            // It's answered with 404 until the person is through. No connection
            // for a moment isn't the end either.
            if let answer = try? await transport.send(request), answer.isFine {
                guard let granted = try? JSONDecoder().decode(Granted.self, from: answer.body) else { throw SignInError.failed(.nextcloud) }
                return granted
            }
        }
        throw SignInError.tooLate
    }

    /// The person may sign in with their email address, but their files are under
    /// their user ID.
    private func credentials(_ server: String, _ granted: Granted) async throws -> ServiceCredentials {
        struct Answer: Decodable {
            struct Body: Decodable { var data: User }
            struct User: Decodable { var id: String }
            var ocs: Body
        }
        let password = Data("\(granted.loginName):\(granted.appPassword)".utf8).base64EncodedString()
        let request = WebRequest(url: try WebForm.url(server + "/ocs/v2.php/cloud/user", [("format", "json")]), headers: ["Authorization": "Basic " + password, "OCS-APIRequest": "true", "Accept": "application/json"])
        let answer = try await transport.sendPatiently(request, to: ServiceKind.nextcloud.name)
        guard answer.isFine, let user = (try? JSONDecoder().decode(Answer.self, from: answer.body))?.ocs.data.id else { throw SignInError.failed(.nextcloud) }
        let name = user + "@" + server.dropFirst("https://".count)
        return ServiceCredentials(kind: .nextcloud, accountID: name, accountName: name, server: server, login: granted.loginName, user: user, password: granted.appPassword)
    }
}
