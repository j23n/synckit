import Foundation

/// A storage service that a library can sync through.
public enum ServiceKind: String, Sendable, Codable, CaseIterable, Hashable {
    // The names are in what's saved and in scanned codes, so never change one.
    case googleDrive = "google-drive"
    case oneDrive = "onedrive"
    case nextcloud

    /// Such as `Google Drive`.
    public var name: String {
        switch self {
        case .googleDrive: "Google Drive"
        case .oneDrive: "OneDrive"
        case .nextcloud: "Nextcloud"
        }
    }

    /// Who the person signs in with, such as `Google`.
    public var company: String {
        switch self {
        case .googleDrive: "Google"
        case .oneDrive: "Microsoft"
        case .nextcloud: "your server"
        }
    }
}

/// An account with a storage service.
public struct ServiceAccount: Sendable, Equatable {
    public let kind: ServiceKind
    /// The service's own ID of it, with the server for Nextcloud. Another one
    /// has other files.
    public let id: String
    /// What the person knows it by, such as `anna@example.org`. Empty when the
    /// service didn't say.
    public let name: String

    public init(kind: ServiceKind, id: String, name: String) { (self.kind, self.id, self.name) = (kind, id, name) }
}

/// What a service answers, before ``ServiceObjectStore`` says it to the engine.
enum ServiceError: Error, Equatable {
    case exists, notFound
    /// The app's folder was there and is gone.
    case cleared
    /// The list has to be fetched from the start.
    case listExpired
    /// The person has to sign in again.
    case signedOut
    case full
    /// No connection to the service.
    case unreachable
    case unavailable(String)
}
