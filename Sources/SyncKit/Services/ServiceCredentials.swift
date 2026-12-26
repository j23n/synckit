import Foundation

/// What opens an account with a service. It's kept in the `SecretStore` only.
struct ServiceCredentials: Codable, Sendable, Equatable {
    var kind: ServiceKind
    var accountID: String
    var accountName: String
    /// Google and Microsoft: gets new access tokens.
    var refreshToken: String?
    var accessToken: String?
    var expiresAt: Date?
    /// Nextcloud: the server's address without a slash at the end, whom the app
    /// signs in as, whose files they are, and a password that is only the app's.
    var server: String?
    var login: String?
    var user: String?
    var password: String?

    var account: ServiceAccount { ServiceAccount(kind: kind, id: accountID, name: accountName) }
}

/// Sends requests in an account's name, and gets new access tokens in time.
actor ServiceSession {
    let service: String
    private let transport: any WebTransport
    private let client: OAuthClient?
    private let secrets: any SecretStore
    private let key: String
    private let clock: @Sendable () -> Date
    private var credentials: ServiceCredentials?
    private var refreshing: Task<ServiceCredentials, any Error>?

    /// - Parameters:
    ///   - key: the credentials' name in `secrets`.
    ///   - client: `nil` for Nextcloud, whose password doesn't expire.
    init(kind: ServiceKind, client: OAuthClient?, transport: any WebTransport, secrets: any SecretStore, key: String, clock: @escaping @Sendable () -> Date = { Date() }) {
        (service, self.client, self.transport, self.secrets, self.key, self.clock) = (kind.name, client, transport, secrets, key, clock)
    }

    /// Throws ``ServiceError/signedOut`` when there are none, and the
    /// Keychain's own error while it's locked.
    func current() throws -> ServiceCredentials {
        if let credentials { return credentials }
        guard let data = try secrets.read(key), let read = try? Wire.decode(ServiceCredentials.self, from: data) else { throw ServiceError.signedOut }
        credentials = read
        return read
    }

    /// Goes on with new ones, after the person signed in again.
    func replace(with new: ServiceCredentials) throws {
        try secrets.write(key, Wire.encode(new))
        refreshing = nil
        credentials = new
    }

    /// Sends a request with the account's authorization. Throws
    /// ``ServiceError/signedOut`` when the service no longer takes it.
    func send(_ request: WebRequest) async throws -> WebResponse {
        let used = try await valid()
        var response = try await transport.sendPatiently(authorized(request, used), to: service)
        if response.status == 401, client != nil {
            // The token may have ended early, such as with a changed clock.
            response = try await transport.sendPatiently(authorized(request, try await refresh(used)), to: service)
        }
        if response.status == 401 { throw ServiceError.signedOut }
        return response
    }

    /// Without the authorization, for an address that has its own.
    func sendPlain(_ request: WebRequest) async throws -> WebResponse { try await transport.sendPatiently(request, to: service) }

    private func authorized(_ request: WebRequest, _ credentials: ServiceCredentials) -> WebRequest {
        var request = request
        if let login = credentials.login, let password = credentials.password {
            request.headers["Authorization"] = "Basic " + Data("\(login):\(password)".utf8).base64EncodedString()
        } else if let token = credentials.accessToken { request.headers["Authorization"] = "Bearer " + token }
        return request
    }

    private func valid() async throws -> ServiceCredentials {
        let credentials = try current()
        guard client != nil else { return credentials }
        if credentials.accessToken != nil, let expiresAt = credentials.expiresAt, expiresAt.timeIntervalSince(clock()) > 60 { return credentials }
        return try await refresh(credentials)
    }

    /// Callers at the same time share one, because a service may take each
    /// refresh token only once. One whose answer was slow finds that `used` was
    /// already renewed.
    private func refresh(_ used: ServiceCredentials) async throws -> ServiceCredentials {
        if let refreshing { return try await refreshing.value }
        if let credentials, credentials != used { return credentials }
        guard let client else { throw ServiceError.signedOut }
        let old = try current(), transport = transport, now = clock()
        guard let token = old.refreshToken else { throw ServiceError.signedOut }
        let task = Task { try await client.refresh(old, token, transport, now: now) }
        refreshing = task
        do {
            let new = try await task.value
            // Not when the person signed in again meanwhile.
            guard credentials == old else { return try current() }
            // Used from now on even if it can't be saved, because the old one
            // may no longer count.
            (credentials, refreshing) = (new, nil)
            try secrets.write(key, Wire.encode(new))
            return new
        } catch {
            if credentials == old { refreshing = nil }
            throw error
        }
    }
}
