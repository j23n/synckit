import Foundation

/// Why signing in to a service didn't work.
public enum SignInError: Error, Equatable, Sendable {
    /// The person said no on the service's page.
    case refused(ServiceKind)
    /// They signed in, but didn't let the app keep files.
    case noFiles(ServiceKind)
    /// The answer wasn't one, or not the one to this try.
    case failed(ServiceKind)
    /// Nobody finished signing in to Nextcloud in time.
    case tooLate
    /// There's no Nextcloud at the address.
    case noServer
    /// The address isn't one, or without encryption.
    case badAddress
    /// It's another account than the one that the library is in.
    case otherAccount(expected: ServiceAccount, got: ServiceAccount)
}

/// Shows a service's own page, and waits until it comes back. SyncKitUI has the
/// system's sheet for it.
public protocol SignInPage: Sendable {
    /// Opens `url` until the page goes to an address with `callbackScheme`, and
    /// returns that one. Closes the page when its task is canceled. Throws
    /// `CancellationError` when the person closes it.
    func open(_ url: URL, callbackScheme: String) async throws -> URL
}
