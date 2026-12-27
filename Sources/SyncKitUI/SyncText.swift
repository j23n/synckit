import Foundation
import SyncKit

/// What the shared screens say, and what an app says about SyncKit's errors.
public struct SyncText: Sendable {
    let app: SyncAppInfo
    /// `iPhone`, `iPad` or `Mac`.
    let device: String
    /// The folder that the library syncs through. `nil` for another place.
    let folder: SyncFolder?
    /// The account that the library syncs through. `nil` for another place.
    let service: ServiceAccount?

    /// Without a folder and an account, the library is in iCloud.
    /// ``SyncModel/text`` has them already.
    ///
    /// - Parameters:
    ///   - folder: the one that the library syncs through
    ///     (``SyncPlaceStore/folder``).
    ///   - service: the same for an account (``SyncPlaceStore/account``).
    @MainActor public init(app: SyncAppInfo, folder: SyncFolder? = nil, service: ServiceAccount? = nil) {
        self.init(app: app, device: Self.deviceNoun, folder: folder, service: service)
    }

    init(app: SyncAppInfo, device: String, folder: SyncFolder? = nil, service: ServiceAccount? = nil) {
        (self.app, self.device, self.folder, self.service) = (app, device, folder, service)
    }

    // MARK: Where the library is

    private var name: String { service?.kind.name ?? "iCloud" }

    /// `iCloud`, `the folder` or `Google Drive`, for the middle of a sentence.
    var there: String { folder == nil ? name : "the folder" }
    /// The same, for the beginning of one.
    var thereFirst: String { folder == nil ? name : "The folder" }
    /// `your iCloud`, `your folder` or `your Google Drive`.
    var yours: String { folder == nil ? "your \(name)" : "your folder" }
    /// The same, for the beginning of a sentence.
    var yoursFirst: String { folder == nil ? "Your \(name)" : "Your folder" }
    /// What to say when nothing more fits there.
    var full: String { folder == nil && service == nil ? "Your iCloud storage is full" : "\(yoursFirst) is full" }
    /// A symbol for it.
    var placeSymbol: String { folder != nil ? "folder" : service != nil ? "externaldrive" : "icloud" }

    /// The address of a Nextcloud server, from an account's name.
    static func server(_ account: String) -> String { account.lastIndex(of: "@").map { String(account[account.index(after: $0)...]) } ?? "" }

    /// `iPhone`, `iPad` or `Mac`, for a device's kind.
    static func noun(_ kind: String) -> String {
        switch kind.lowercased() {
        case "mac": "Mac"
        case "ipad": "iPad"
        case "iphone": "iPhone"
        default: "device"
        }
    }

    static func symbol(_ kind: String) -> String {
        switch kind.lowercased() {
        case "mac": "laptopcomputer"
        case "ipad": "ipad"
        default: "iphone"
        }
    }

    // MARK: Errors

    /// What to tell the person when something throws `error`: an edit, a
    /// download, or anything on these screens.
    public func text(for error: any Error) -> String {
        switch error {
        case let error as SyncError: text(for: error)
        case ObjectStoreError.unavailable(CloudKitObjectStore.storageFull): "Your iCloud storage is full."
        case ObjectStoreError.unavailable(CloudKitObjectStore.signedOut): "Sign in to iCloud on this \(device) first."
        case ObjectStoreError.unavailable(SyncPlaceStore.folderGone): "\(app.name) can’t open its folder."
        case ObjectStoreError.unavailable(ServiceObjectStore.storageFull): "\(yoursFirst) is full."
        case ObjectStoreError.unavailable(ServiceObjectStore.signedOut): "Sign in to \(there) again."
        case ObjectStoreError.unavailable(ServiceObjectStore.unreachable) where service?.kind == .nextcloud && !(service?.name.isEmpty ?? true): "\(Self.server(service?.name ?? "")) can’t be reached."
        case let error as SignInError: text(for: error)
        case ObjectStoreError.unavailable(let reason): Self.sentence(reason)
        case is ObjectStoreError: "Another device changed something at the same moment. Try again."
        case is CloudDataCleared where service != nil: "\(app.name)’s folder is gone from \(yours). Sync asks whether to go on."
        case is CloudDataCleared: "\(app.name)’s data was deleted from your iCloud. Sync asks whether to go on."
        case is CloudAccountChanged: "Another iCloud account is signed in. Sync asks whether to use it."
        case _ where isKeychainFailure(error): "The keys for your library can’t be read right now. Unlock this \(device) and try again."
        default: Self.sentence(error.localizedDescription)
        }
    }

    private func isKeychainFailure(_ error: any Error) -> Bool {
        #if canImport(Security)
        error is KeychainSecretStore.Failure
        #else
        false
        #endif
    }

    private func text(for error: SignInError) -> String {
        switch error {
        case .refused(let kind): "\(app.name) can’t sync through \(kind.name) without your permission."
        case .noFiles(let kind): "\(app.name) may not keep files in your \(kind.name). Sign in again, and allow that too."
        case .failed(let kind): "Signing in to \(kind.name) didn’t work. Try again."
        case .tooLate: "Nobody signed in in time. Try again."
        case .noServer: "There’s no Nextcloud at this address, or it can’t be reached. Check the address."
        case .badAddress: "That isn’t a server’s address. It looks like cloud.example.org, and needs https."
        case .otherAccount(let expected, let got): "\(got.name) doesn’t have your library. Sign in as \(expected.name). To move to another account, turn off sync and set it up again."
        }
    }

    private func text(for error: SyncError) -> String {
        switch error {
        case .alreadySetUp: "\(yoursFirst) already has a \(app.name) library. Join it from this \(device)."
        case .notSetUp: "This \(device) isn’t set up for sync."
        case .notReady: "This \(device) is still reading what your other devices have. Try again in a moment."
        case .thisDevice: "A device can’t remove itself. Remove it on another one."
        case .removed: "This \(device) was removed on another device."
        case .wrongCode: "That recovery code doesn’t open your library. It may have been changed on another device."
        case .codeExpired: "The code has expired or was used already. Start again with a new one."
        case .untrusted: "The other device’s answer couldn’t be checked. Start again with a new code."
        case .incomplete, .keyringIncomplete: "\(thereFirst) doesn’t show everything your devices wrote yet. Try again later."
        case .notOnEverySide: "One of those devices can’t be kept. Leave it out, and add it again afterwards."
        case .needsNewerApp: "Another device has a newer version of \(app.name). Update it on this \(device)."
        case .keyringStalemate: "Your devices removed each other. Your recovery code settles it."
        case .deleted: "This was deleted on another device."
        case .tooLarge: "This holds too much to sync. Split it into smaller parts."
        case .unsound: "This change couldn’t be saved."
        case .inUse: "\(app.name) is already open on this \(device)."
        case .unreadableCopy: app.keepsOwnLibrary ? "Sync’s copy of \(app.itOrThem) can’t be opened, because its key is missing."
            : "The library on this \(device) can’t be opened, because its key is missing."
        case .contentLost: "A file on this \(device) is damaged. Add it again."
        case .notUploadedYet: "This file is still on the device that added it. Open \(app.name) there."
        case .notDownloaded: "This file isn’t on this \(device) yet."
        case .damaged, .unknownKeyring, .replaced: "Something in \(yours) is damaged or hasn’t arrived yet. Try again later."
        }
    }

    /// Why the library, or only sync, can't be opened. It may be all the app
    /// shows, so it doesn't say that the rest works.
    func openingFailure(_ error: any Error) -> String {
        let isUnreadable = error as? SyncError == .unreadableCopy, reason = text(for: error)
        let moved = isUnreadable ? " That happens when it was moved from another device." : ""
        if app.keepsOwnLibrary {
            return "Your \(app.content) \(app.isOrAre) safe on this \(device), but \(app.isPlural ? "don’t" : "doesn’t") sync. \(reason)\(moved)"
        }
        return reason + moved + (isUnreadable ? " If you have sync, join again to get your \(app.content) back. What this \(device) hadn’t sent is lost." : "")
    }

    static func sentence(_ text: String) -> String {
        guard let last = text.last else { return "Something went wrong. Try again." }
        return ".!?…".contains(last) ? text : text + "."
    }

    // MARK: Codes

    /// What the person typed so far, in groups of four, as the other device or
    /// their note shows the code. `nil` when the field shows it like that
    /// already, or when it holds something else, such as what a QR code holds.
    static func codeGroups(_ typed: String) -> String? {
        let typed = typed.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let characters = typed.filter { !$0.isWhitespace && $0 != "-" }
        guard characters.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        let grouped = stride(from: 0, to: characters.count, by: 4).map { String(characters.dropFirst($0).prefix(4)) }.joined(separator: " ")
        return grouped == typed ? nil : grouped
    }

    // MARK: Times and sizes

    /// `just now`, `at 14:02`, `yesterday` or `14 June`, for after `Synced`.
    static func moment(_ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if now.timeIntervalSince(date) < 60 { return "just now" }
        var style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) { return "at " + date.formatted(style.hour().minute()) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "yesterday" }
        style = style.day().month(.wide)
        return date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? style : style.year())
    }

    /// The number and its unit stay on one line.
    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)).replacing(" ", with: "\u{a0}") }

    static func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count.formatted()) files" }
}

extension SyncText {
    /// `iPhone`, `iPad` or `Mac`: what the screens call this device.
    @MainActor public static var deviceNoun: String { noun(deviceKind) }
}
