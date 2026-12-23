#if canImport(Security)
import Foundation
import Security

/// Keeps secrets in the Keychain. An item can be read after the device was
/// unlocked once, so sync goes on while it's locked. It never leaves the
/// device: not to iCloud Keychain, and not in a backup that is restored
/// elsewhere.
public struct KeychainSecretStore: SecretStore {
    public struct Failure: Error, Equatable, LocalizedError, CustomStringConvertible {
        public let status: OSStatus
        public var description: String { SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)" }
        public var errorDescription: String? { description }
    }

    public let service: String
    private let fallsBackToLoginKeychain: Bool

    /// - Parameters:
    ///   - service: names the app's secrets, such as `com.example.app.sync`.
    ///     Two libraries on one device need two names.
    ///   - fallsBackToLoginKeychain: on a Mac, an app that isn't signed by a
    ///     team may not use the Keychain that iOS has too. With `true`, such
    ///     a build keeps its secrets in the login keychain, which a backup
    ///     and a new Mac get a copy of. Pass it only in builds that people
    ///     don't get, such as tests and Debug builds. Such a build can't see
    ///     what a signed one saved, so never run it over a signed build's
    ///     folder: its secrets look missing. It changes nothing on iOS.
    public init(service: String, fallsBackToLoginKeychain: Bool = false) {
        self.service = service
        self.fallsBackToLoginKeychain = fallsBackToLoginKeychain
    }

    private enum Place {
        /// The Keychain that iOS has too.
        case device
        /// The Mac's older one.
        case login
    }

    private var places: [Place] {
        #if os(macOS)
        fallsBackToLoginKeychain ? [.device, .login] : [.device]
        #else
        [.device]
        #endif
    }

    private func query(_ name: String, in place: Place) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: name,
            kSecUseDataProtectionKeychain: place == .device,
        ]
        // The login keychain doesn't know this attribute.
        if place == .device { query[kSecAttrSynchronizable] = false }
        return query
    }

    #if os(macOS)
    /// Whether this build may use the Keychain that iOS has too. A Mac build
    /// that isn't signed by a team is told that nothing is there when it
    /// looks, and is refused only when it adds something. So this adds an
    /// item and removes it again, once.
    private static let mayUseDeviceKeychain: Bool = {
        let item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "SyncKit.KeychainSecretStore.probe",
            kSecAttrAccount: UUID().uuidString,
            kSecUseDataProtectionKeychain: true,
            kSecAttrSynchronizable: false,
        ]
        var added = item
        added[kSecValueData] = Data([0])
        added[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(added as CFDictionary, nil)
        if status == errSecSuccess { SecItemDelete(item as CFDictionary) }
        return status != errSecMissingEntitlement
    }()
    #endif

    /// Whether `status` only says that this build may not use `place`, and
    /// there's another one to try.
    private func isRefused(_ status: OSStatus, in place: Place) -> Bool {
        status == errSecMissingEntitlement && place != places.last
    }

    /// `nil` only when there is no such secret. SyncKit takes that as a sign
    /// that this device lost its keys, so everything else throws, a locked
    /// Keychain included, and a build that may not use the Keychain.
    public func read(_ name: String) throws -> Data? {
        for place in places {
            var query = query(name, in: place)
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            var result: CFTypeRef?
            var status = SecItemCopyMatching(query as CFDictionary, &result)
            #if os(macOS)
            // Nothing found may only mean that this build may not look.
            if status == errSecItemNotFound, place == .device, !Self.mayUseDeviceKeychain { status = errSecMissingEntitlement }
            #endif
            if status == errSecItemNotFound || isRefused(status, in: place) { continue }
            guard status == errSecSuccess else { throw Failure(status: status) }
            guard let data = result as? Data else { throw Failure(status: errSecDecode) }
            return data
        }
        return nil
    }

    public func write(_ name: String, _ data: Data) throws {
        for place in places {
            let query = query(name, in: place)
            // Also for an item that an older store of the app made otherwise.
            var changes: [CFString: Any] = [kSecValueData: data]
            if place == .device { changes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
            var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(changes) { $1 } as CFDictionary, nil)
                // Another process, such as the app's extension, added it just
                // now.
                if status == errSecDuplicateItem { status = SecItemUpdate(query as CFDictionary, changes as CFDictionary) }
            }
            if status == errSecSuccess { return }
            guard isRefused(status, in: place) else { throw Failure(status: status) }
        }
    }

    /// Does nothing when the secret is already gone.
    public func remove(_ name: String) throws {
        for place in places {
            let status = SecItemDelete(query(name, in: place) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound || isRefused(status, in: place) else { throw Failure(status: status) }
        }
    }
}
#endif
