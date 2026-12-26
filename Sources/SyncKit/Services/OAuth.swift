import Crypto
import Foundation

/// How the app signs people in to Google or Microsoft: OAuth 2.0 with PKCE and
/// without a client secret, on the company's own page (RFC 8252).
struct OAuthClient: Sendable, Equatable {
    let kind: ServiceKind
    let clientID: String
    let redirect: String

    static func google(clientID: String) -> OAuthClient {
        // `123-abc.apps.googleusercontent.com`, the other way round.
        let scheme = clientID.split(separator: ".").reversed().joined(separator: ".")
        return OAuthClient(kind: .googleDrive, clientID: clientID, redirect: scheme + ":/oauth2redirect")
    }

    static func microsoft(clientID: String, redirect: String) -> OAuthClient { OAuthClient(kind: .oneDrive, clientID: clientID, redirect: redirect) }

    /// What the page of the service comes back with.
    var callbackScheme: String { String(redirect.prefix { $0 != ":" }) }

    private var page: String {
        kind == .googleDrive ? "https://accounts.google.com/o/oauth2/v2/auth" : "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"
    }
    private var tokens: String {
        kind == .googleDrive ? "https://oauth2.googleapis.com/token" : "https://login.microsoftonline.com/common/oauth2/v2.0/token"
    }
    /// The one that the store can't do without.
    private var filesScope: String {
        kind == .googleDrive ? "https://www.googleapis.com/auth/drive.file" : "https://graph.microsoft.com/Files.ReadWrite.AppFolder"
    }
    private var scopes: String { (kind == .googleDrive ? "openid email " : "openid profile email offline_access ") + filesScope }

    /// One try to sign in.
    struct Attempt: Sendable {
        let url: URL
        fileprivate let state: String
        fileprivate let verifier: String
    }

    /// - Parameter hint: the account to suggest. The service lets the person
    ///   choose another one.
    func begin(hint: String?) throws -> Attempt {
        let state = Self.random(), verifier = Self.random()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var query = [("client_id", clientID), ("redirect_uri", redirect), ("response_type", "code"), ("scope", scopes), ("state", state),
                     ("code_challenge", challenge), ("code_challenge_method", "S256")]
        // Without this, the page may go on at once with whoever is signed in.
        if let hint, !hint.isEmpty { query.append(("login_hint", hint)) } else { query.append(("prompt", "select_account")) }
        return Attempt(url: try WebForm.url(page, query), state: state, verifier: verifier)
    }

    /// Goes on with the address that the page came back with.
    func finish(_ attempt: Attempt, _ callback: URL, _ transport: any WebTransport, now: Date) async throws -> ServiceCredentials {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let answer = Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
        // Anything else isn't the answer to this try.
        guard answer["state"] == attempt.state else { throw SignInError.failed(kind) }
        if let error = answer["error"] { throw error == "access_denied" ? SignInError.refused(kind) : SignInError.failed(kind) }
        guard let code = answer["code"], !code.isEmpty else { throw SignInError.failed(kind) }
        let reply = try await tokens([("grant_type", "authorization_code"), ("code", code), ("code_verifier", attempt.verifier), ("redirect_uri", redirect)], transport)
        guard let granted = reply.scope, granted.split(separator: " ").contains(where: { isFilesScope($0) }) else { throw SignInError.noFiles(kind) }
        guard let refresh = reply.refresh_token, let person = reply.id_token.flatMap(Self.person) else { throw SignInError.failed(kind) }
        return ServiceCredentials(kind: kind, accountID: person.sub, accountName: person.email ?? person.preferred_username ?? "", refreshToken: refresh,
                                  accessToken: reply.access_token, expiresAt: now.addingTimeInterval(reply.expires_in ?? 0))
    }

    /// Microsoft may say it without the address in front.
    private func isFilesScope(_ scope: Substring) -> Bool {
        scope.lowercased() == filesScope.lowercased() || kind == .oneDrive && scope.lowercased() == "files.readwrite.appfolder"
    }

    func refresh(_ old: ServiceCredentials, _ token: String, _ transport: any WebTransport, now: Date) async throws -> ServiceCredentials {
        var fields = [("grant_type", "refresh_token"), ("refresh_token", token)]
        if kind == .oneDrive { fields.append(("scope", scopes)) }
        let reply = try await tokens(fields, transport)
        var new = old
        (new.accessToken, new.expiresAt) = (reply.access_token, now.addingTimeInterval(reply.expires_in ?? 0))
        // Microsoft gives a new one each time.
        if let next = reply.refresh_token { new.refreshToken = next }
        return new
    }

    private struct Tokens: Decodable {
        var access_token: String
        var expires_in: Double?
        var refresh_token: String?
        var id_token: String?
        var scope: String?
    }

    private func tokens(_ fields: [(String, String)], _ transport: any WebTransport) async throws -> Tokens {
        let response = try await transport.sendPatiently(WebForm.post(tokens, [("client_id", clientID)] + fields), to: kind.name)
        if response.isFine, let tokens = try? JSONDecoder().decode(Tokens.self, from: response.body) { return tokens }
        struct Failure: Decodable { var error: String }
        switch (try? JSONDecoder().decode(Failure.self, from: response.body))?.error {
        // The refresh token ended, or the person took the access away.
        case "invalid_grant", "interaction_required", "consent_required", "login_required": throw ServiceError.signedOut
        case let reason?: throw ServiceError.unavailable("\(kind.name) refused the sign-in (\(reason))")
        case nil: throw ServiceError.unavailable("\(kind.name) can’t be used right now")
        }
    }

    private struct Person: Decodable {
        var sub: String
        var email: String?
        var preferred_username: String?
    }

    /// Whose tokens they are. They came straight from the company over TLS, so
    /// the signature adds nothing (OpenID Connect Core, 3.1.3.7).
    private static func person(_ token: String) -> Person? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var text = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        return Data(base64Encoded: text).flatMap { try? JSONDecoder().decode(Person.self, from: $0) }
    }

    private static func random() -> String { base64URL(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }) }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
