import Foundation

/// The storage services that an app offers as places to sync, next to iCloud and
/// a folder.
///
/// Google and Microsoft want to know each app. It gets a client ID from them,
/// which isn't a secret, and a service without one isn't offered. Nextcloud needs
/// nothing.
public struct SyncServices: Sendable {
    let clients: [ServiceKind: OAuthClient]
    let hasNextcloud: Bool
    let folder: URL
    let secrets: any SecretStore
    let deviceName: String
    let transport: any WebTransport
    let clock: @Sendable () -> Date
    /// Shorter in tests.
    var interval: TimeInterval = 3
    var signInInterval: Duration = .seconds(2)

    /// - Parameters:
    ///   - googleClientID: of an iOS client in the Google Cloud console, such as
    ///     `123-abc.apps.googleusercontent.com`. The Mac app uses the same one.
    ///   - microsoftClientID: the application ID in Microsoft Entra.
    ///   - microsoftRedirect: a redirect URI of the platform for mobile and
    ///     desktop applications there, such as `msauth.com.example.app://auth`.
    ///   - folder: keeps the list of an account's files, encrypted.
    ///   - secrets: keeps the sign-in. Use the engine's.
    ///   - deviceName: what a Nextcloud server calls this device in the person's
    ///     settings, such as `LocalMusic (iPhone)`.
    public init(googleClientID: String? = nil, microsoftClientID: String? = nil, microsoftRedirect: String? = nil, hasNextcloud: Bool = true,
                folder: URL, secrets: any SecretStore, deviceName: String) {
        self.init(googleClientID: googleClientID, microsoftClientID: microsoftClientID, microsoftRedirect: microsoftRedirect, hasNextcloud: hasNextcloud,
                  folder: folder, secrets: secrets, deviceName: deviceName, transport: SystemWeb()) { Date() }
    }

    init(googleClientID: String?, microsoftClientID: String?, microsoftRedirect: String?, hasNextcloud: Bool,
         folder: URL, secrets: any SecretStore, deviceName: String, transport: any WebTransport, clock: @escaping @Sendable () -> Date) {
        var clients: [ServiceKind: OAuthClient] = [:]
        if let googleClientID { clients[.googleDrive] = .google(clientID: googleClientID) }
        if let microsoftClientID, let microsoftRedirect { clients[.oneDrive] = .microsoft(clientID: microsoftClientID, redirect: microsoftRedirect) }
        (self.clients, self.hasNextcloud, self.folder, self.secrets, self.deviceName, self.transport, self.clock) = (clients, hasNextcloud, folder, secrets, deviceName, transport, clock)
    }

    /// The ones that the person can choose, in the order to show them.
    public var available: [ServiceKind] { ServiceKind.allCases.filter { $0 == .nextcloud ? hasNextcloud : clients[$0] != nil } }

    /// Has the person sign in on the service's own page. Nothing is kept until
    /// the result goes to ``SyncPlaceStore/tryService(_:)``.
    ///
    /// - Parameters:
    ///   - server: the address that the person typed, for Nextcloud.
    ///   - hint: the account's name to suggest, if there is one.
    public func signIn(to kind: ServiceKind, server: String = "", hint: String? = nil, on page: any SignInPage) async throws -> SignedInService {
        do {
            if kind == .nextcloud {
                return SignedInService(credentials: try await NextcloudSignIn(transport: transport, deviceName: deviceName, interval: signInInterval).signIn(server, page))
            }
            guard let client = clients[kind] else { throw SignInError.failed(kind) }
            let attempt = try client.begin(hint: hint), callback = try await page.open(attempt.url, callbackScheme: client.callbackScheme)
            return SignedInService(credentials: try await client.finish(attempt, callback, transport, now: clock()))
        } catch ServiceError.unreachable { throw kind == .nextcloud ? SignInError.noServer : ObjectStoreError.unavailable(ServiceObjectStore.unreachable) } catch ServiceError.unavailable(let reason) {
            throw ObjectStoreError.unavailable(reason)
        } catch is ServiceError { throw SignInError.failed(kind) }
    }

    /// The store of an account whose credentials are in `secrets` under `key`.
    func store(_ kind: ServiceKind, key: String, account: String, folderName: String) -> ServiceObjectStore {
        let session = ServiceSession(kind: kind, client: clients[kind], transport: transport, secrets: secrets, key: key, clock: clock)
        let service: any StorageService = switch kind {
        case .googleDrive: GoogleDriveService(session: session, folderName: folderName)
        case .oneDrive: OneDriveService(session: session, folderName: folderName)
        case .nextcloud: NextcloudService(session: session, folderName: folderName)
        }
        return ServiceObjectStore(service: service, account: account, folder: folder, secrets: secrets, interval: interval, clock: clock)
    }
}

/// An account that the person just signed in to.
public struct SignedInService: Sendable {
    let credentials: ServiceCredentials
    public var account: ServiceAccount { credentials.account }
}
