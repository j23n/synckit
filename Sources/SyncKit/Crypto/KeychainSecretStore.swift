#if canImport(Security)
import Foundation
import Security

/// Keeps secrets in the Keychain. An item can be read after the device was
/// unlocked once, so sync goes on while it's locked. It never leaves the
/// device: not to iCloud Keychain, and not in a backup that is restored
/// elsewhere.
///
/// A Mac has a second, older keychain, the login keychain. A Mac build
/// without a provisioning profile may use only that one: a build that isn't
/// signed, and a signed one with no entitlement that needs a profile. A build
/// from TestFlight or the App Store always has a profile.
public struct KeychainSecretStore: SecretStore {
    public struct Failure: Error, Equatable, LocalizedError, CustomStringConvertible {
        public let status: OSStatus
        public var description: String { SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)" }
        public var errorDescription: String? { description }
    }

    public let service: String
    private let fallsBackToLoginKeychain: Bool
    private let device: any KeychainItems
    /// Only a Mac has one.
    private let login: (any KeychainItems)?
    private let mayUseDevice: Bool

    /// - Parameters:
    ///   - service: names the app's secrets, such as `com.example.app.sync`.
    ///     Two libraries on one device need two names. An app that kept its
    ///     secrets under a name before keeps that name, so they are found.
    ///   - fallsBackToLoginKeychain: whether a Mac build without a
    ///     provisioning profile keeps its secrets in the login keychain,
    ///     which a backup and a new Mac get a copy of. Without it, such a
    ///     build throws. Pass `true` when the app has such a build that must
    ///     work, and then in every build of the app, so that each knows
    ///     where the others keep the secrets. It changes nothing on iOS.
    ///
    /// A build with a profile moves what it finds in the login keychain into
    /// the device's Keychain, whatever it was told here. With the fallback it
    /// also leaves a note in the login keychain for each secret it keeps. A
    /// build without a profile can't look into the device's Keychain, and
    /// the note tells it that the secret is there: it throws then, and never
    /// takes the secret as missing.
    public init(service: String, fallsBackToLoginKeychain: Bool = false) {
        #if os(macOS)
        self.init(
            service: service, fallsBackToLoginKeychain: fallsBackToLoginKeychain,
            device: SystemKeychain(isLogin: false), login: SystemKeychain(isLogin: true), mayUseDevice: SystemKeychain.mayUseDevice)
        #else
        self.init(service: service, fallsBackToLoginKeychain: false, device: SystemKeychain(isLogin: false), login: nil, mayUseDevice: true)
        #endif
    }

    /// For tests, which bring keychains of their own.
    init(service: String, fallsBackToLoginKeychain: Bool, device: any KeychainItems, login: (any KeychainItems)?, mayUseDevice: Bool) {
        self.service = service
        self.fallsBackToLoginKeychain = fallsBackToLoginKeychain
        self.device = device
        self.login = login
        self.mayUseDevice = mayUseDevice
    }

    /// The notes are items of their own in the login keychain, under this
    /// name.
    var noteService: String { service + ".in-device-keychain" }
    private static let note = Data("This secret is in the Keychain that only a build with a provisioning profile may use.".utf8)

    private func check(_ status: OSStatus, or allowed: OSStatus = errSecSuccess) throws {
        guard status == errSecSuccess || status == allowed else { throw Failure(status: status) }
    }

    /// What a keychain answered: `nil` when it has no such item.
    private func secret(_ answer: (status: OSStatus, data: Data?)) throws -> Data? {
        if answer.status == errSecItemNotFound { return nil }
        try check(answer.status)
        guard let secret = answer.data else { throw Failure(status: errSecDecode) }
        return secret
    }

    /// The keychain of a build that may not use the device's. Throws without
    /// the fallback, and for a secret that has a note: it's in the device's
    /// Keychain, where this build can't read, change or remove it.
    private func loginAlone(for name: String) throws -> any KeychainItems {
        guard fallsBackToLoginKeychain, let login else { throw Failure(status: errSecMissingEntitlement) }
        let status = login.has(service: noteService, name: name)
        if status == errSecSuccess { throw Failure(status: errSecMissingEntitlement) }
        try check(status, or: errSecItemNotFound)
        return login
    }

    /// `nil` only when there is no such secret. SyncKit takes that as a sign
    /// that this device lost its keys, so everything else throws, a locked
    /// Keychain included, and a build that may not use the Keychain.
    public func read(_ name: String) throws -> Data? {
        guard mayUseDevice else { return try secret(loginAlone(for: name).read(service: service, name: name)) }
        if let found = try secret(device.read(service: service, name: name)) { return found }
        // A build without a profile may have kept it in the login keychain.
        guard let login, let found = try secret(login.read(service: service, name: name)) else { return nil }
        try write(name, found)
        // What stays behind is never read again: the device's Keychain has it
        // now.
        _ = login.remove(service: service, name: name)
        return found
    }

    public func write(_ name: String, _ data: Data) throws {
        guard mayUseDevice else { return try check(loginAlone(for: name).write(service: service, name: name, data)) }
        try check(device.write(service: service, name: name, data))
        // The secret is safe by now, so a login keychain that can't take the
        // note doesn't fail the write.
        if fallsBackToLoginKeychain, let login { _ = login.write(service: noteService, name: name, Self.note) }
    }

    /// Does nothing when the secret is already gone.
    public func remove(_ name: String) throws {
        guard mayUseDevice else { return try check(loginAlone(for: name).remove(service: service, name: name), or: errSecItemNotFound) }
        try check(device.remove(service: service, name: name), or: errSecItemNotFound)
        guard let login else { return }
        // An item left in the login keychain would come back with the next
        // read, and a note would keep a build without a profile out for good.
        try check(login.remove(service: service, name: name), or: errSecItemNotFound)
        try check(login.remove(service: noteService, name: name), or: errSecItemNotFound)
    }
}

/// What the store asks of one keychain. Each answers with the system's
/// status, `errSecItemNotFound` when there is no such item.
protocol KeychainItems: Sendable {
    func read(service: String, name: String) -> (status: OSStatus, data: Data?)
    /// Whether there is such an item, without reading what it holds. The
    /// login keychain may ask the person before another build reads that.
    func has(service: String, name: String) -> OSStatus
    func write(service: String, name: String, _ data: Data) -> OSStatus
    func remove(service: String, name: String) -> OSStatus
}

struct SystemKeychain: KeychainItems {
    /// The Mac's login keychain, not the Keychain that iOS has too.
    let isLogin: Bool

    private func query(service: String, name: String) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: name,
            kSecUseDataProtectionKeychain: !isLogin,
        ]
        // The login keychain doesn't know this attribute.
        if !isLogin { query[kSecAttrSynchronizable] = false }
        return query
    }

    func read(service: String, name: String) -> (status: OSStatus, data: Data?) {
        var query = query(service: service, name: name)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func has(service: String, name: String) -> OSStatus {
        var query = query(service: service, name: name)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &result)
    }

    func write(service: String, name: String, _ data: Data) -> OSStatus {
        let query = query(service: service, name: name)
        // Also for an item that an older store of the app made otherwise.
        var changes: [CFString: Any] = [kSecValueData: data]
        if !isLogin { changes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
        var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(changes) { $1 } as CFDictionary, nil)
            // Another process, such as the app's extension, added it just
            // now.
            if status == errSecDuplicateItem { status = SecItemUpdate(query as CFDictionary, changes as CFDictionary) }
        }
        return status
    }

    func remove(service: String, name: String) -> OSStatus {
        SecItemDelete(query(service: service, name: name) as CFDictionary)
    }

    #if os(macOS)
    /// Whether this build may use the Keychain that iOS has too. A Mac build
    /// without a provisioning profile is told that nothing is there when it
    /// looks, and is refused only when it adds something. So this adds an
    /// item and removes it again, once.
    static let mayUseDevice: Bool = {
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
}
#endif
