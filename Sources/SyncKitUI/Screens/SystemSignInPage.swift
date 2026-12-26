#if canImport(AuthenticationServices) && canImport(SwiftUI)
import AuthenticationServices
import SwiftUI
import SyncKit

/// A service's page in the system's sheet, or in the browser on a Mac. The app
/// never sees what the person types there.
struct SystemSignInPage: SignInPage {
    func open(_ url: URL, callbackScheme: String) async throws -> URL {
        guard let window = await SignInSession.frontWindow else { throw await SignInSession.failure }
        return try await SignInSession(window: window).open(url, callbackScheme: callbackScheme)
    }
}

@MainActor
private final class SignInSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var waiting: CheckedContinuation<URL, any Error>?
    private let window: ASPresentationAnchor

    init(window: ASPresentationAnchor) { self.window = window }

    func open(_ url: URL, callbackScheme: String) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting = continuation
                start(url, callbackScheme)
            }
        } onCancel: {
            Task { @MainActor in
                self.session?.cancel()
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func start(_ url: URL, _ scheme: String) {
        guard !Task.isCancelled else { return finish(.failure(CancellationError())) }
        // The system doesn't say on which thread it calls this.
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { @Sendable url, error in
            let isClosed = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
            Task { @MainActor in
                if let url { self.finish(.success(url)) } else { self.finish(.failure(isClosed ? CancellationError() : Self.failure)) }
            }
        }
        session.presentationContextProvider = self
        self.session = session
        if !session.start() { finish(.failure(Self.failure)) }
    }

    static var failure: any Error { ObjectStoreError.unavailable("The page to sign in couldn’t be opened. Try again.") }

    /// Only the first result counts.
    private func finish(_ result: Result<URL, any Error>) {
        waiting?.resume(with: result)
        (waiting, session) = (nil, nil)
    }

    static var frontWindow: ASPresentationAnchor? {
        #if os(iOS)
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
        #else
        return NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow ?? NSApplication.shared.windows.first(where: \.isVisible)
        #endif
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}
#endif
