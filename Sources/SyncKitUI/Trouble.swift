import Foundation
import SyncKit

/// Why the last sync, or the last transfer of files, didn't work.
enum SyncTrouble: Sendable, Equatable {
    /// It's tried again by itself.
    case waits(String)
    case signedOut
    /// The sign-in to a storage service ended.
    case needsSignIn
    case storageFull
    /// The folder that the library syncs through can't be opened.
    case folderGone
    case dataCleared
    case accountChanged
    /// Devices disagree, and this one can't go on without the recovery code.
    case stalemate
    case needsNewerApp
    /// It's tried again too, but says something the person may act on.
    case other(String)

    init(_ error: any Error, _ text: SyncText) {
        switch error {
        case ObjectStoreError.unavailable(CloudKitObjectStore.signedOut): self = .signedOut
        case ObjectStoreError.unavailable(ServiceObjectStore.signedOut): self = .needsSignIn
        case ObjectStoreError.unavailable(CloudKitObjectStore.storageFull), ObjectStoreError.unavailable(ServiceObjectStore.storageFull): self = .storageFull
        case ObjectStoreError.unavailable(SyncPlaceStore.folderGone): self = .folderGone
        case is ObjectStoreError: self = .waits(text.text(for: error))
        case is CloudDataCleared: self = .dataCleared
        case is CloudAccountChanged: self = .accountChanged
        case SyncError.keyringStalemate: self = .stalemate
        case SyncError.needsNewerApp: self = .needsNewerApp
        default: self = .other(text.text(for: error))
        }
    }

    /// Whether a card says it already.
    var hasCard: Bool {
        switch self {
        case .waits, .signedOut, .other: false
        case .needsSignIn, .storageFull, .folderGone, .dataCleared, .accountChanged, .stalemate, .needsNewerApp: true
        }
    }

    /// Whether files that ran into it go on once a sync works. A sync says
    /// nothing about the room for files, or about what is wrong with one.
    var endsWithSync: Bool {
        switch self {
        case .storageFull, .other: false
        case .waits, .signedOut, .needsSignIn, .folderGone, .dataCleared, .accountChanged, .stalemate, .needsNewerApp: true
        }
    }
}

/// Which library this device left when the person turned sync off.
enum TurnedOff: String, Sendable {
    /// Other devices have it, and can add this one again.
    case shared
    /// Nobody else has it, so only the recovery code opens it.
    case alone
}

/// Everything that the screens show about sync, as it was last read.
struct SyncStatus: Sendable, Equatable {
    var hasStore = true
    /// Whether this build can use iCloud. One that can't may still have a folder.
    var hasCloud = true
    /// Whether there is more than a folder to choose.
    var hasSeveralPlaces: Bool { hasCloud || !services.isEmpty }
    /// Whether the app lets the person sync through a folder.
    var mayUseFolder = false
    /// What the app calls its own folder there.
    var folderName: String?
    /// The folder that the library syncs through. `nil` for another place.
    var folder: SyncFolder?
    /// The account that the library syncs through. `nil` for another place.
    var service: ServiceAccount?
    /// The storage services that the person can choose.
    var services: [ServiceKind] = []
    var phase = SyncEngine.Phase.off
    var devices: [SyncDevice] = []
    var lastSynced: Date?
    var recoveryCodeSavedAt: Date?
    var contents: SyncContents?
    /// Whether the store has a library that this device isn't in. `nil` while
    /// that isn't known.
    var vaultExists: Bool?
    var report = SyncReport()
    var trouble: SyncTrouble?
    /// Only what sending and fetching files ran into.
    var transferTrouble: SyncTrouble?
    var transfers = SyncTransfers()
    /// What the folder hasn't sent on yet.
    var uploads = SyncUploads()
    /// Since when that hasn't become less.
    var uploadsSince: Date?
    /// Files that would be lost with the old iCloud account.
    var filesElsewhere = 0
    /// What came back after it was deleted, with who did what.
    var returned: [EntityID: Revival] = [:]
    /// The names of devices and entities that something here is about.
    var deviceNames: [String: String] = [:]
    var titles: [EntityID: String] = [:]
    /// Since when something in the reports has been wrong.
    var since: [String: Date] = [:]
    /// The person wants this library apart from any other in iCloud.
    var staysApart = false
    /// The person turned sync off on this device.
    var turnedOff: TurnedOff?
    /// The other vaults that the person wants apart.
    var apartFrom: Set<String> = []
    /// When the person last said that a quiet device is still theirs.
    var quietKept: [String: Date] = [:]

    /// Whether nothing more fits where the library syncs through.
    var isFull: Bool { trouble == .storageFull || transferTrouble == .storageFull }

    /// Whether the person can turn on sync, even if they have to choose a place
    /// first.
    var canSync: Bool { hasStore || mayUseFolder }

    /// The places besides iCloud, for the middle of a sentence.
    var otherPlaces: String { services.isEmpty ? "a folder that you choose" : services.map(\.name).joined(separator: ", ") + " or a folder that you choose" }
    /// A symbol for them.
    var otherSymbol: String { services.isEmpty ? "folder" : "externaldrive" }

    /// Whether iCloud has a library, for a list of places. It's only known while
    /// this device looks there.
    func foundInCloud(_ app: SyncAppInfo) -> String? {
        guard folder == nil, service == nil, let vaultExists else { return nil }
        return vaultExists ? "It has a \(app.name) library" : "No \(app.name) library found"
    }
}

/// Turns the status into cards, the most pressing first.
struct SyncCards {
    let text: SyncText
    let status: SyncStatus
    let now: Date

    /// The ID of the card that says that nothing more fits.
    static let full = "full"

    static let hour: TimeInterval = 3600, day: TimeInterval = 86400
    /// After so long, a device that hasn't synced is worth a question.
    static let quietTime = 90 * day
    /// What ``SyncStatus/since`` calls a service that doesn't answer.
    static let unreachable = "unreachable"
    /// After so long without progress, the person hears that a folder's files
    /// don't go up.
    static let stuckTime = 2 * day

    private var app: SyncAppInfo { text.app }
    private var device: String { text.device }
    private var report: SyncReport { status.report }

    private func name(_ id: String) -> String { status.deviceNames[id].flatMap { $0.isEmpty ? nil : $0 } ?? "A device" }

    private func lasted(_ key: String, _ time: TimeInterval) -> Bool { status.since[key].map { now.timeIntervalSince($0) >= time } ?? false }

    /// What to keep in ``SyncStatus/since`` after a report: what's new starts
    /// now, and what's over is gone.
    static func since(_ old: [String: Date], after report: SyncReport, now: Date) -> [String: Date] {
        var keys: Set<String> = []
        if !report.rejected.isEmpty { keys.insert("rejected") }
        if !report.unavailable.isEmpty { keys.insert("unavailable") }
        if report.isLeftOut { keys.insert("leftOut") }
        if report.isWaitingForKeyring, report.waitingFor.isEmpty { keys.insert("unavailable") }
        keys.formUnion(report.waitingFor.map { "waiting/" + $0 })
        keys.formUnion(report.behind.map { "behind/" + $0 })
        return Dictionary(uniqueKeysWithValues: keys.map { ($0, min(old[$0] ?? now, now)) })
    }

    var all: [SyncCard] {
        guard status.hasStore else { return [] }
        return account + place + membership + notes + returned
    }

    // MARK: The account

    private var isOn: Bool { status.phase == .on || status.phase == .catchingUp }

    private func service(_ account: ServiceAccount) -> [SyncCard] {
        guard isOn else { return [] }
        let name = account.kind.name, safe = "Your \(app.content) \(app.isOrAre) safe on this \(device)."
        let turnOff = SyncCard.Action("Turn Off Sync", .turnOff)
        if status.trouble == .needsSignIn || status.transferTrouble == .needsSignIn {
            let whose = account.kind == .nextcloud ? "on your server" : "in your \(account.kind.company) account"
            return [SyncCard(id: "signIn", title: "Sign in to \(name) again", text: "The sign-in ended, or access was removed \(whose). \(safe)", actions: [.init("Sign In", .signIn), turnOff])]
        }
        if status.trouble == .dataCleared || status.transferTrouble == .dataCleared {
            return [SyncCard(
                id: "cleared", title: "Your library is gone from \(name)",
                text: "\(app.name)’s folder there was moved or deleted. This \(device) can upload what it has.\(lost)", actions: [.init("Upload Again", .startAgain), turnOff])]
        }
        if status.isFull {
            let left = status.transfers.uploadsLeft
            return [SyncCard(
                id: SyncCards.full, title: text.full,
                text: (left > 0 ? "\(SyncText.files(left)) can’t go up" : "Changes from this \(device) can’t go up") + " until there’s room. \(safe)",
                actions: (account.kind == .nextcloud ? [] : [.init("Manage Storage", .manageStorage)]) + [.init("Try Again", .syncNow)])]
        }
        if account.kind == .nextcloud, lasted(Self.unreachable, Self.day), let since = status.since[Self.unreachable] {
            return [SyncCard(
                id: "unreachable", title: "Your Nextcloud server doesn’t answer",
                text: "\(SyncText.server(account.name)) can’t be reached since \(SyncText.moment(since, now: now)). \(app.name) keeps trying.",
                actions: [.init("Change Address", .signIn), turnOff])]
        }
        return []
    }

    // MARK: iCloud

    private var account: [SyncCard] {
        if let service = status.service { return self.service(service) }
        var cards: [SyncCard] = []
        switch status.trouble {
        case .dataCleared:
            cards.append(SyncCard(
                id: "cleared", title: "\(app.name)’s data in iCloud was deleted",
                text: "Your \(app.content) \(app.isOrAre) still on this \(device), but no longer \(app.isPlural ? "sync" : "syncs"). To go on, everything on this \(device) goes up again.\(lost)",
                actions: [.init("Sync Again", .startAgain)]))
        case .accountChanged:
            cards.append(SyncCard(
                id: "account", title: "Another iCloud account is signed in",
                text: "Sign in to the old one to go on. Or move your library to this account.\(lost)",
                actions: [.init("Use This Account", .startAgain, confirmation: .init(
                    title: "Move your library to this account?",
                    text: "Everything on this \(device) goes up to it. Your other devices need this account too.\(lost)", button: "Use This Account"))]))
        default: break
        }
        if status.isFull {
            let left = status.transfers.uploadsLeft
            cards.append(SyncCard(
                id: SyncCards.full, title: text.full,
                text: (left > 0 ? "\(SyncText.files(left)) can’t go up." : "Changes from this \(device) can’t go up.") + " Make room in iCloud, or get more storage. Your \(app.content) \(app.isOrAre) safe on this \(device).",
                actions: [.init("Try Again", .syncNow), .init("Open Settings", .openCloudSettings)]))
        }
        return cards
    }

    // MARK: The folder

    private var place: [SyncCard] {
        guard let folder = status.folder, isOn else { return [] }
        if status.trouble == .folderGone || status.transferTrouble == .folderGone {
            return [SyncCard(
                id: "gone", title: "\(app.name) can’t open its folder",
                text: "It was moved or deleted, or \(app.name) may no longer open it. Your \(app.content) \(app.isOrAre) safe on this \(device).",
                actions: [.init("Choose Folder", .chooseFolder), .init("Turn Off Sync", .turnOff)])]
        }
        guard status.uploads.objects > 0, let since = status.uploadsSince, now.timeIntervalSince(since) >= Self.stuckTime else { return [] }
        let days = Int(now.timeIntervalSince(since) / Self.day), count = status.uploads.files
        let what = count > 0 ? "\(SyncText.files(count)) \(count == 1 ? "has" : "have")" : "Changes from this \(device) have"
        let why = folder.isInCloudDrive ? "Your iCloud storage may be full, or iCloud Drive is off." : "Open the app that the folder belongs to, and check that it syncs."
        return [SyncCard(
            id: "stuck", title: "\(folder.place ?? "Your folder") isn’t uploading",
            text: "\(what) waited for \(days) days. \(why)",
            actions: (folder.isInCloudDrive ? [.init("Open Settings", .openCloudSettings)] : []) + [.init("Not Now", .waitForUploads)])]
    }

    /// What can't come along, because only the old place has it.
    private var lost: String {
        guard status.filesElsewhere > 0 else { return "" }
        let count = SyncText.files(status.filesElsewhere)
        return " \(count) \(status.filesElsewhere == 1 ? "isn’t" : "aren’t") on this \(device) and can’t come along."
    }

    // MARK: Who is in the library

    private var membership: [SyncCard] {
        var cards: [SyncCard] = []
        if status.phase == .removed {
            cards.append(SyncCard(
                id: "removed", title: "This \(device) was removed",
                text: "Another of your devices removed it. Your \(app.content) \(app.isOrAre) still here, but no longer \(app.isPlural ? "sync" : "syncs"). What you changed here goes along when you join again.",
                actions: [.init("Join Another Device", .join)]))
        }
        if status.phase == .off, status.vaultExists == true, status.contents != nil, !status.staysApart, status.turnedOff == nil {
            cards.append(SyncCard(
                id: "found", title: "This \(device) doesn’t sync",
                text: "\(text.yoursFirst) has a \(app.name) library that this \(device) isn’t in. That’s so after it was restored from a backup, too.",
                actions: [.init("Join Another Device", .join), .init("Keep Them Apart", .keepApart(nil))]))
        }
        for id in report.heldFor.sorted() {
            cards.append(SyncCard(
                id: "held/" + id, title: "Is “\(name(id))” still yours?",
                text: "Another device removed it, but it’s still there. This \(device) sends nothing until you decide.",
                actions: [remove(id, "Remove It"), .init("Keep It", .trust(id))]))
        }
        // Removing one of those settles it.
        if report.heldFor.isEmpty, report.isKeyringDisputed || status.trouble == .stalemate {
            cards.append(SyncCard(
                id: "disputed", title: "Your devices don’t agree",
                text: "Two of them removed each other, or the recovery code was changed on two at once. So they may not see each other’s changes.",
                actions: [.init("Settle It", .settle)]))
        }
        if report.isLeftOut, lasted("leftOut", Self.hour) {
            cards.append(SyncCard(
                id: "leftOut", title: "This \(device) isn’t in the list of devices",
                text: "Another change came in between when it was added. Open \(app.name) on the device that added it. If that doesn’t help, join again.",
                actions: [.init("Join Again", .join)]))
        }
        if let other = report.otherVault, !status.staysApart, !status.apartFrom.contains(other.vault) {
            cards.append(SyncCard(
                id: "second", title: "There’s a second library",
                text: other.wins ? "Another of your devices turned on sync at the same time. Join it from here, and both are one."
                    : "Another of your devices turned on sync at the same time. Add it here, and both are one.",
                actions: [other.wins ? .init("Join Another Device", .join) : .init("Add a Device", .addDevice), .init("Keep Them Apart", .keepApart(other.vault))]))
        }
        return cards
    }

    private func remove(_ id: String, _ title: String) -> SyncCard.Action {
        .init(title, .remove(id), confirmation: .init(
            title: "Remove “\(name(id))”?", text: "It keeps what’s on it, but gets nothing new. What it hasn’t sent yet doesn’t arrive.", button: "Remove"))
    }

    // MARK: What to know

    private var notes: [SyncCard] {
        var cards: [SyncCard] = []
        if report.needsNewerApp || status.trouble == .needsNewerApp {
            cards.append(SyncCard(id: "newer", title: "Update \(app.name)", text: "Another device has a newer version, and this one can’t read all its changes. Nothing is lost."))
        }
        if report.recoveryCodeChanged {
            cards.append(SyncCard(
                id: "code", title: "Your recovery code was changed",
                text: "Another device changed it, so the one you saved before no longer works. If it wasn’t you, remove the devices you don’t know.",
                actions: [.init("OK", .acknowledgeCode)]))
        }
        for id in report.waitingFor.subtracting(report.heldFor).sorted() where lasted("waiting/" + id, Self.day) {
            cards.append(SyncCard(
                id: "waiting/" + id, title: "Sync waits for “\(name(id))”",
                text: "It wrote something that hasn’t arrived in more than a day. Open \(app.name) on it. If that doesn’t help, or you no longer have it, remove it.",
                actions: [remove(id, "Remove It")]))
        }
        if !report.tooLarge.isEmpty {
            let names = report.tooLarge.map { status.titles[$0].map { "“\($0)”" } ?? "One without a name" }.sorted()
            cards.append(SyncCard(
                id: "tooLarge", title: "Something holds too much to sync",
                text: "\(names.formatted(.list(type: .and))). Split \(names.count == 1 ? "it" : "them") into smaller parts, then delete the large \(names.count == 1 ? "one" : "ones") on each device."))
        }
        let behind = report.behind.subtracting(report.waitingFor).filter { lasted("behind/" + $0, 3 * Self.day) }.map { "“\(name($0))”" }.sorted()
        if !behind.isEmpty {
            cards.append(SyncCard(
                id: "behind", title: "Some changes don’t arrive",
                text: "Changes from \(behind.formatted(.list(type: .and))) are missing. Open \(app.name) there."))
        }
        if lasted("rejected", Self.day) {
            cards.append(SyncCard(
                id: "damaged", title: "Something in \(text.there) is damaged",
                text: "Some changes from your other devices can’t be read. Open \(app.name) on each of them, so that they can send them again."))
        } else if lasted("unavailable", Self.day) {
            cards.append(SyncCard(
                id: "unavailable", title: "\(text.thereFirst) doesn’t show everything",
                text: "Some of what your other devices wrote hasn’t arrived in more than a day. It’s tried again by itself."))
        }
        for quiet in status.devices where report.quietDevices.contains(quiet.id) && isLongQuiet(quiet) {
            cards.append(SyncCard(
                id: "quiet/" + quiet.id, title: "Do you still use “\(quiet.name)”?",
                text: "It last synced \(SyncText.moment(quiet.lastSynced ?? quiet.addedAt, now: now)). Until it does or you remove it, what you delete stays in \(text.there).",
                actions: [remove(quiet.id, "Remove It"), .init("Keep It", .keepQuiet(quiet.id))]))
        }
        return cards
    }

    private func isLongQuiet(_ device: SyncDevice) -> Bool {
        now.timeIntervalSince(device.lastSynced ?? device.addedAt) >= Self.quietTime
            && status.quietKept[device.id].map { now.timeIntervalSince($0) >= Self.quietTime } ?? true
    }

    /// More than this many that came back share a card.
    static let mostReturned = 3

    /// What came back, by name.
    var returnedItems: [ReturnedItem] {
        status.returned.map { id, revival in
            ReturnedItem(id: id, title: status.titles[id].map { "“\($0)”" },
                         text: "It was deleted on “\(name(revival.deletedOn))”, but changed on “\(name(revival.editedOn))” meanwhile.")
        }
        .sorted { one, other in
            switch (one.title, other.title) {
            case (let title?, let next?) where title != next: title.localizedStandardCompare(next) == .orderedAscending
            case (_?, nil): true
            case (nil, _?): false
            default: one.id < other.id
            }
        }
    }

    private var returned: [SyncCard] {
        let items = returnedItems
        guard items.count > Self.mostReturned else {
            return items.map { item in
                SyncCard(id: "returned/" + item.id.description, title: "\(item.title ?? "Something you deleted") is back", text: item.text,
                         actions: [.init("Keep It", .keepEntities([item.id])), .init("Delete It", .deleteEntities([item.id]))])
            }
        }
        let names = items.prefix(2).compactMap(\.title)
        let who = names.isEmpty ? "They" : (names + ["\((items.count - names.count).formatted()) more"]).formatted(.list(type: .and))
        return [SyncCard(
            id: "returned", title: "\(items.count.formatted()) things you deleted are back",
            text: "\(who) were deleted on one device, but changed or added again on another.",
            actions: [.init("Keep All", .keepEntities(items.map(\.id))), .init("Choose…", .showReturned)])]
    }
}

/// Something that came back after it was deleted.
struct ReturnedItem: Identifiable, Sendable, Equatable {
    let id: EntityID
    /// In quotes. `nil` when the app can't tell.
    let title: String?
    let text: String
}

/// The first line of ``SyncView``: whether everything is where it should be.
/// An app can show it elsewhere too, such as in a sidebar
/// (``SyncModel/headline``).
public struct SyncHeadline: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Everything is up to date.
        case good
        /// Something is on its way.
        case busy
        /// Changes or files wait, because the last try didn't work or the
        /// person has to decide something.
        case waits
    }

    public let kind: Kind
    /// Such as `Up to date` or `126 files left to upload`.
    public let title: String
    /// Such as `Synced just now`, or why something waits.
    public let detail: String?
    /// Whether all is synced, and only questions wait for the person.
    private(set) var asksPerson = false

    private static let goOn = "You can go on using the app."

    init(_ status: SyncStatus, isSyncing: Bool, isPaused: Bool, questions: Int = 0, now: Date, text: SyncText) {
        let device = text.device, app = text.app, arrivalNote = app.arrivalNote
        let synced = status.lastSynced.map { "Synced \(SyncText.moment($0, now: now))" }
        // Into the folder first, and from there on.
        let left = max(status.transfers.uploadsLeft, status.uploads.files), download = status.transfers.download.flatMap { $0.done < $0.total ? $0 : nil }
        if status.isFull {
            // The card above says what's full.
            (kind, title, detail) = (.waits, left > 0 ? "\(SyncText.files(left)) left to upload" : "Changes wait on this \(device)", "Uploads go on once there’s room.")
        } else if isPaused {
            (kind, title, detail) = (.waits, "Changes wait on this \(device)", synced)
        } else if status.trouble == .signedOut {
            (kind, title, detail) = (.waits, "Sign in to iCloud", "Changes wait on this \(device) until then.")
        } else if case .waits(let reason)? = status.trouble {
            (kind, title, detail) = (.waits, "Changes wait on this \(device)", "\(reason) It’s tried again by itself.")
        } else if case .other(let reason)? = status.trouble {
            (kind, title, detail) = (.waits, "The last sync didn’t work", reason)
        } else if status.phase == .catchingUp {
            (kind, title, detail) = (.busy, "Getting your library", arrivalNote)
        } else if left > 0 {
            let reason: String? = if case .waits(let reason)? = status.transferTrouble { reason } else if case .other(let reason)? = status.transferTrouble { reason } else { nil }
            let uploading = status.folder?.place.map { "\($0) uploads them, also when \(app.name) is closed." } ?? Self.goOn
            (kind, title, detail) = (status.transferTrouble == nil ? .busy : .waits, "\(SyncText.files(left)) left to upload", reason ?? uploading)
        } else if let download {
            (kind, title, detail) = (.busy, "Getting your files", "\(download.done.formatted()) of \(download.total.formatted()) \(download.unit)")
        } else if status.lastSynced == nil {
            (kind, title, detail) = (.busy, "Syncing for the first time", Self.goOn)
        } else if isSyncing {
            (kind, title, detail) = (.busy, "Syncing", synced)
        } else if questions > 0 {
            (kind, title, detail) = (.waits, questions == 1 ? "1 question for you" : "\(questions.formatted()) questions for you", synced)
            asksPerson = true
        } else {
            (kind, title, detail) = (.good, "Up to date", synced.map { $0 + (status.folder != nil ? ", through a folder" : status.service.map { ", through \($0.kind.name)" } ?? "") })
        }
    }
}
