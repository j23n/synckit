import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A request to a storage service.
struct WebRequest: Sendable, Equatable {
    var method = "GET"
    var url: URL
    var headers: [String: String] = [:]
    var body: Data?
}

struct WebResponse: Sendable {
    var status: Int
    /// The names in lowercase.
    var headers: [String: String] = [:]
    var body = Data()

    var isFine: Bool { (200..<300).contains(status) }
}

/// Sends requests. It never follows a redirect, because that could take a
/// token to another server. Tests have services in memory.
protocol WebTransport: Sendable {
    func send(_ request: WebRequest) async throws -> WebResponse
}

/// The system's. It keeps no cookies and no copies of what it fetched.
final class SystemWeb: WebTransport {
    private let session: URLSession

    init() {
        let settings = URLSessionConfiguration.ephemeral
        (settings.urlCache, settings.httpCookieStorage, settings.urlCredentialStorage) = (nil, nil, nil)
        settings.httpShouldSetCookies = false
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Without any progress. A large object may take much longer in all.
        settings.timeoutIntervalForRequest = 60
        session = URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    func send(_ request: WebRequest) async throws -> WebResponse {
        var sent = URLRequest(url: request.url)
        sent.httpMethod = request.method
        sent.httpBody = request.body
        for (name, value) in request.headers { sent.setValue(value, forHTTPHeaderField: name) }
        let (body, response) = try await session.data(for: sent)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let headers = response.allHeaderFields.compactMap { name, value in (name as? String).map { ($0.lowercased(), "\(value)") } }
        return WebResponse(status: response.statusCode, headers: Dictionary(headers) { $1 }, body: body)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    }
}

extension WebTransport {
    /// Sends a request, and says in ``ServiceError`` what a server can't do
    /// now. A server that has too much to do gets the request again after a
    /// while.
    func sendPatiently(_ request: WebRequest, to service: String, attempts: Int = 4) async throws -> WebResponse {
        var attempt = 1
        while true {
            let response: WebResponse
            do { response = try await send(request) } catch let error as URLError {
                if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
                throw ServiceError.unreachable
            }
            guard response.status == 429 || (500...504).contains(response.status) || response.status == 509 || response.isGoogleRateLimit else { return response }
            // What it asks for, or 1, 2 and 4 seconds with a little chance, so
            // that devices don't come back together.
            let wait = response.headers["retry-after"].flatMap(Double.init) ?? pow(2, Double(attempt - 1)) * Double.random(in: 0.75...1.25)
            guard attempt < attempts, wait <= 30 else { throw ServiceError.unavailable("\(service) is busy") }
            attempt += 1
            try await Task.sleep(for: .seconds(max(wait, 0)))
        }
    }
}

extension WebResponse {
    /// Google also says it with 403.
    fileprivate var isGoogleRateLimit: Bool {
        guard status == 403 else { return false }
        // `rateLimitExceeded` or `userRateLimitExceeded`
        return String(decoding: body, as: UTF8.self).contains("ateLimitExceeded")
    }
}

/// Builds addresses and forms.
enum WebForm {
    /// What stays as it is everywhere in an address.
    private static let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: plain) ?? "" }

    static func encode(_ fields: [(String, String)]) -> String { fields.map { escape($0) + "=" + escape($1) }.joined(separator: "&") }

    static func url(_ base: String, _ query: [(String, String)] = []) throws -> URL {
        guard let url = URL(string: query.isEmpty ? base : base + "?" + encode(query)) else { throw URLError(.badURL) }
        return url
    }

    static func post(_ base: String, _ fields: [(String, String)], headers: [String: String] = [:]) throws -> WebRequest {
        WebRequest(method: "POST", url: try url(base), headers: headers.merging(["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"]) { $1 },
                   body: Data(encode(fields).utf8))
    }
}
