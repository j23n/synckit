#if canImport(SwiftUI) && DEBUG
import SwiftUI
import SyncKit

/// Every shared screen with made-up content, for previews and pictures. Only
/// in Debug builds.
public enum SyncPicture: String, CaseIterable, Sendable {
    case welcome, welcomeFound = "welcome-found", welcomeTint = "welcome-tint", offer
    case off, offOptions = "off-options", offFound = "off-found", noCloud = "no-cloud", on, onColor = "on-color", onOwnLibrary = "on-own-library", uploading, questions, returned, full, removed
    case turnOn = "turn-on", turnOnRoom = "turn-on-room", fullOffer = "full-offer", keeping, statusRow = "status-row", statusSidebar = "status-sidebar", appQuestions = "app-questions", recoveryCode = "recovery-code"
    case turnOff = "turn-off", turnOffAlone = "turn-off-alone", turnOffFetching = "turn-off-fetching", turnOffMissing = "turn-off-missing"
    case turnedOff = "turned-off", turnedOffAlone = "turned-off-alone"
    case addDevice = "add-device", addNumber = "add-number", added
    case join, joinKeep = "join-keep", joinLooking = "join-looking", joinNumber = "join-number", joinDifferent = "join-different", joinRefused = "join-refused"
    case recover, recoverDevices = "recover-devices", recoverRemoving = "recover-removing", recoverColor = "recover-color", recoverSides = "recover-sides", settle
    case returnedList = "returned-list", redacted, arrival, broken, brokenSync = "broken-sync"
    case folderOff = "folder-off", folderOnly = "folder-only", folderOnlyOffer = "folder-only-offer", folderPlaces = "folder-places", folderAbout = "folder-about", folderCheck = "folder-check", folderOther = "folder-other", folderLibrary = "folder-library", folderOn = "folder-on"
    case folderUploading = "folder-uploading", folderGone = "folder-gone", folderStuck = "folder-stuck", folderAgain = "folder-again", folderAdd = "folder-add"
    case folderJoinPlace = "folder-join-place", folderJoin = "folder-join", folderJoinWrong = "folder-join-wrong", folderRecover = "folder-recover"
    case serviceOff = "service-off", serviceOnlyOffer = "service-only-offer", servicePlaces = "service-places", serviceAbout = "service-about", serviceServer = "service-server", serviceAccount = "service-account"
    case serviceSmall = "service-small", serviceLibrary = "service-library", serviceOn = "service-on", serviceSignIn = "service-sign-in", serviceAgain = "service-again", serviceFull = "service-full"
    case serviceGone = "service-gone", serviceSilent = "service-silent", serviceMoved = "service-moved", serviceAdd = "service-add", serviceTurnOff = "service-turn-off"
    case serviceJoinPlace = "service-join-place", serviceJoin = "service-join", serviceJoinWrong = "service-join-wrong", serviceRecover = "service-recover"

    /// - Parameters:
    ///   - icon: the app's icon.
    ///   - now: the time in the picture.
    @MainActor public func view(app: SyncAppInfo, icon: Image, now: Date = Date()) -> some View { PictureView(picture: self, app: app, icon: icon, now: now) }
}

private struct PictureView: View {
    let picture: SyncPicture
    let app: SyncAppInfo
    let icon: Image
    let now: Date

    private static let code = RecoveryCode()

    private var kind: String { SyncText.deviceKind }

    private var ownLibrary: SyncAppInfo {
        var app = app
        app.keepsOwnLibrary = true
        return app
    }

    private var storage: SyncStorage {
        picture == .onOwnLibrary ? SyncStorage(LocalSize(blobs: 310_000_000, database: 24_000_000), own: [SyncStoragePart("Songs and covers", bytes: 420_000_000)], app: ownLibrary)
            : SyncStorage(LocalSize(blobs: 3_800_000_000, database: 24_000_000), own: [], app: app)
    }

    private var folder: SyncFolder {
        let isOther = picture == .folderOther
        return SyncFolder(url: URL(fileURLWithPath: "/Music/\(app.name) Sync"), picked: isOther ? "Backup" : "Music", place: isOther ? "Dropbox" : SyncFolder.cloudDrive, tellsUploads: !isOther)
    }

    private var account: ServiceAccount {
        switch picture {
        case .serviceSilent, .serviceMoved: ServiceAccount(kind: .nextcloud, id: "mia", name: "mia@cloud.example.org")
        case .serviceGone: ServiceAccount(kind: .oneDrive, id: "mia", name: "mia@example.org")
        default: ServiceAccount(kind: .googleDrive, id: "mia", name: "mia@example.org")
        }
    }

    private var devices: [SyncDevice] {
        let day: TimeInterval = 86400
        return [
            SyncDevice(id: "me", name: "Mia’s \(SyncText.deviceNoun)", kind: kind, isThisDevice: true, addedAt: now - 80 * day, lastSynced: now),
            SyncDevice(id: "air", name: "MacBook Air", kind: "mac", isThisDevice: false, addedAt: now - 60 * day, lastSynced: now - 2 * 3600),
            SyncDevice(id: "pad", name: "iPad", kind: "ipad", isThisDevice: false, addedAt: now - 20 * day, lastSynced: now - 9 * day),
        ]
    }

    private var status: SyncStatus {
        var status = SyncStatus()
        status.contents = SyncContents("212 songs and 9 playlists", bytes: 3_800_000_000)
        status.vaultExists = false
        if picture.rawValue.hasPrefix("folder-") { (status.mayUseFolder, status.folderName) = (true, folder.name) }
        if picture.rawValue.hasPrefix("service-") { (status.mayUseFolder, status.folderName, status.services) = (true, folder.name, ServiceKind.allCases) }
        switch picture {
        case .serviceOnlyOffer: (status.hasStore, status.hasCloud) = (false, false)
        case .serviceOff, .servicePlaces, .serviceAbout, .serviceServer, .serviceAccount, .serviceSmall, .serviceLibrary, .serviceJoinPlace, .serviceJoin, .serviceJoinWrong, .serviceRecover: break
        case .folderOnly, .folderOnlyOffer: (status.hasStore, status.hasCloud) = (false, false)
        case .folderOff, .folderPlaces, .folderAbout, .folderCheck, .folderOther, .folderLibrary, .folderJoinPlace, .folderJoin, .folderJoinWrong, .folderRecover: break
        case .welcome, .welcomeTint: status.contents = nil
        case .welcomeFound: (status.contents, status.vaultExists) = (nil, true)
        case .offFound: (status.contents, status.vaultExists) = (nil, true)
        case .noCloud: status.trouble = .signedOut
        case .turnedOff: (status.turnedOff, status.vaultExists) = (.shared, true)
        case .turnedOffAlone: (status.turnedOff, status.vaultExists) = (.alone, true)
        case .offer, .off, .offOptions, .turnOn, .turnOnRoom, .join, .joinKeep, .joinLooking, .joinNumber, .joinDifferent, .joinRefused, .recover, .broken, .brokenSync: break
        default:
            status.phase = picture == .arrival ? .catchingUp : picture == .removed ? .removed : .on
            status.devices = picture == .removed ? [] : devices
            status.lastSynced = now
            status.recoveryCodeSavedAt = now - 80 * 86400
        }
        switch picture {
        case .serviceOn, .serviceAdd: status.service = account
        case .serviceTurnOff: (status.service, status.devices) = (account, Array(devices.prefix(1)))
        case .serviceSignIn, .serviceAgain: (status.service, status.trouble) = (account, .needsSignIn)
        case .serviceGone: (status.service, status.trouble) = (account, .dataCleared)
        case .serviceFull:
            (status.service, status.transferTrouble) = (account, .storageFull)
            status.transfers = SyncTransfers(uploadsLeft: 126)
        case .serviceSilent, .serviceMoved:
            (status.service, status.trouble) = (account, .waits("cloud.example.org can’t be reached."))
            status.since[SyncCards.unreachable] = now - 2 * 86400
            status.lastSynced = now - 2 * 86400
        case .folderOn, .folderAdd: status.folder = folder
        case .folderUploading, .folderStuck:
            status.folder = folder
            status.uploads = SyncUploads(files: 126, objects: 940)
            status.uploadsSince = picture == .folderStuck ? now - 2.5 * 86400 : now
        case .folderGone, .folderAgain:
            status.folder = folder
            status.trouble = .folderGone
            status.lastSynced = now - 86400
        case .uploading: status.transfers = SyncTransfers(uploadsLeft: 126)
        case .full, .fullOffer:
            status.transfers = SyncTransfers(uploadsLeft: 126)
            status.transferTrouble = .storageFull
        case .questions:
            status.trouble = .accountChanged
            status.filesElsewhere = 38
            status.report.heldFor = ["old"]
            status.deviceNames = ["old": "Old iPhone"]
        case .settle: status.report.isKeyringDisputed = true
        case .turnOffAlone: status.devices = Array(devices.prefix(1))
        case .returned, .returnedList:
            status.deviceNames = ["me": devices[0].name, "air": devices[1].name]
            for title in ["Blue Harbor", "Evening Train", "Paper Boats", "Quiet Hours", "Seven Bridges", "Slow Rain", "The Long Field"] {
                guard let id = EntityID.random(kind: "song") else { continue }
                status.titles[id] = title
                status.returned[id] = Revival(deletedOn: "me", deletedAt: now - 7200, editedOn: "air", editedAt: now - 3600)
            }
        default: break
        }
        return status
    }

    private var model: SyncModel {
        let model = SyncModel(app: picture == .onOwnLibrary ? ownLibrary : app, showing: status, storage: storage, device: SyncText.deviceNoun, now: now)
        if picture == .appQuestions { model.appQuestions = 2 }
        return model
    }

    var body: some View {
        let model = model
        switch picture {
        case .welcome, .welcomeFound: SyncWelcomeView(model: model, icon: icon) {}
        case .welcomeTint:
            SyncWelcomeView(model: model, icon: icon) {}.background(Color.page).environment(\.syncTextOnTint, .black).tint(Color(red: 0.45, green: 0.85, blue: 0.8)).environment(\.colorScheme, .dark)
        case .offer, .fullOffer, .folderOnlyOffer, .serviceOnlyOffer: ScrollView { SyncOfferView(model: model).padding(16) }.background(Color.page)
        case .off, .offFound, .noCloud, .on, .onOwnLibrary, .uploading, .questions, .returned, .full, .removed, .turnedOff, .turnedOffAlone, .folderOff, .folderOnly, .folderOn, .folderUploading, .folderGone, .folderStuck, .serviceOff, .serviceOn, .serviceSignIn, .serviceFull, .serviceGone, .serviceSilent: NavigationStack { SyncView(model: model) }
        case .offOptions:
            // The app's text color around the page doesn't reach the buttons.
            NavigationStack {
                SyncView(model: model, showsOptionsWhenOff: true, options: { Section("Songs") { Toggle("Import new ones", isOn: .constant(true)) } })
            }.foregroundStyle(Color(red: 0.2, green: 0.1, blue: 0.4))
        case .onColor:
            NavigationStack { SyncView(model: model).scrollContentBackground(.hidden).background(Color(red: 0.93, green: 0.9, blue: 0.97)) }.environment(\.syncCardColor, .white).environment(\.colorScheme, .light)
        case .keeping: NavigationStack { SyncView(model: model, keeping: SyncKeepsFiles("songs", keepsAll: .constant(false), freeable: 2_100_000_000) { true }) }
        case .statusRow: Form { SyncStatusRow(model: model) }.formStyle(.grouped)
        case .statusSidebar:
            NavigationSplitView {
                List {
                    Label("Songs", systemImage: "music.note")
                    Button {} label: { SyncStatusRow(model: model) }.buttonStyle(.plain)
                    Label("Playlists", systemImage: "music.note.list")
                }
            } detail: { Text("Songs") }
        case .appQuestions: NavigationStack { SyncView(model: model, questions: { Section("Questions") { Text("Which name is right?"); Text("Which date is right?") } }) }
        case .arrival: SyncArrivalView(model: model)
        case .broken: SyncOpeningFailureView(app: app, error: SyncError.unreadableCopy, retry: {}, startAgain: {})
        case .brokenSync: SyncOpeningFailureView(app: ownLibrary, error: SyncError.unreadableCopy, retry: {}, startAgain: {})
        default: NavigationStack { sheet(model) }
        }
    }

    @ViewBuilder private func sheet(_ model: SyncModel) -> some View {
        switch picture {
        case .turnOn: NewCodeView(model: model, purpose: .turnOn, code: Self.code) { _ in }
        case .turnOnRoom: CloudRoomView(model: model, next: {}) { _ in }
        case .turnOff: TurnOffView(model: model, flow: TurnOffFlow(model, step: .question, filesLeft: 38)) { _ in }
        case .turnOffAlone: TurnOffView(model: model) { _ in }
        case .turnOffFetching: TurnOffView(model: model, flow: TurnOffFlow(model, step: .fetching, filesLeft: 38)) { _ in }
        case .turnOffMissing: TurnOffView(model: model, flow: TurnOffFlow(model, step: .missing, filesLeft: 38)) { _ in }
        case .recoveryCode: RecoveryCodeView(model: model) { _ in }
        case .addDevice: AddDeviceView(model: model, flow: AddDeviceFlow(model, step: .code(PairingCode(app: "made.up")))) { _ in }
        case .addNumber: AddDeviceView(model: model, flow: AddDeviceFlow(model, step: .number(.init(name: "iPad", kind: "ipad", number: "418207")))) { _ in }
        case .added: AddDeviceView(model: model, flow: AddDeviceFlow(model, step: .added("iPad"))) { _ in }
        case .join: join(model, .code)
        case .folderJoinPlace, .serviceJoinPlace: join(model, .place)
        case .folderPlaces, .servicePlaces: turnOnElsewhere(model, .place)
        case .serviceAbout: turnOnElsewhere(model, .signIn(.googleDrive))
        case .serviceServer: turnOnElsewhere(model, .signIn(.nextcloud))
        case .serviceAccount: turnOnElsewhere(model, .account(account), roomLeft: 11_200_000_000)
        case .serviceSmall: turnOnElsewhere(model, .account(account), roomLeft: 1_900_000_000)
        case .serviceLibrary: turnOnElsewhere(model, .libraryIn(account))
        case .serviceAgain, .serviceMoved: SignInAgainView(model: model) { _ in }
        case .serviceAdd: AddDeviceView(model: model, flow: AddDeviceFlow(model, step: .code(PairingCode(app: "made.up", service: JoinFlow.service(account))))) { _ in }
        case .serviceTurnOff: TurnOffView(model: model) { _ in }
        case .serviceJoin: join(model, .signIn(account.kind, account.name))
        case .serviceJoinWrong: join(model, .noLibraryIn(ServiceAccount(kind: account.kind, id: "work", name: "mia@work.example"), account.name))
        case .serviceRecover: RecoverView(model: model, flow: RecoverFlow(model, step: .place)) { _ in }
        case .folderAbout: turnOnElsewhere(model, .about)
        case .folderCheck, .folderOther: turnOnElsewhere(model, .check(folder))
        case .folderLibrary: turnOnElsewhere(model, .library(folder))
        case .folderAgain: ReplaceFolderView(model: model) { _ in }
        case .folderAdd: AddDeviceView(model: model, flow: AddDeviceFlow(model, step: .code(PairingCode(app: "made.up", folder: JoinFlow.folder(folder))))) { _ in }
        case .folderJoin: join(model, .folder(JoinFlow.folder(folder)))
        case .folderJoinWrong: join(model, .noLibrary(SyncFolder(url: folder.url, picked: "Scans", place: SyncFolder.cloudDrive, tellsUploads: true), JoinFlow.folder(folder)))
        case .folderRecover: RecoverView(model: model, flow: RecoverFlow(model, step: .place)) { _ in }
        case .joinKeep: join(model, .question(.addOrRemove(SyncContents("212 songs and 9 playlists"))))
        case .joinLooking: join(model, .stillLooking(PairingCode(app: "org.example.sample").groups))
        case .joinNumber: join(model, .number("418207"))
        case .joinDifferent: join(model, .different)
        case .joinRefused: join(model, .refused)
        case .recoverDevices: recover(model, [side("one", devices)], .devices)
        case .recoverRemoving: recover(model, [side("one", devices)], .devices, asks: true)
        case .recoverColor:
            recover(model, [side("one", devices)], .devices).environment(\.syncPageColor, Color(red: 0.93, green: 0.9, blue: 0.97)).environment(\.syncCardColor, .white).environment(\.colorScheme, .light)
        case .recoverSides: recover(model, [side("one", devices), side("two", Array(devices.suffix(1)))], .sides)
        case .settle: SettleView(model: model) { _ in }
        case .redacted: AddDeviceView(model: model, flow: AddDeviceFlow(model, step: .code(PairingCode(app: "made.up")))) { _ in }.redacted(reason: .privacy)
        case .returnedList: ReturnedView(model: model) { _ in }
        default: RecoverView(model: model) { _ in }
        }
    }

    private func join(_ model: SyncModel, _ step: JoinFlow.Step) -> some View { JoinView(model: model, flow: JoinFlow(model, step: step), recover: {}) { _ in } }

    private func turnOnElsewhere(_ model: SyncModel, _ step: FolderFlow.Step, roomLeft: Int64? = nil) -> some View {
        TurnOnElsewhereView(model: model, flow: FolderFlow(model, step: step, roomLeft: roomLeft), useCloud: {}, join: {}) { _ in }
    }

    private func recover(_ model: SyncModel, _ sides: [KeyringSide], _ step: RecoverFlow.Step, asks: Bool = false) -> some View {
        let flow = RecoverFlow(model, sides: sides, step: step)
        return RecoverView(model: model, flow: flow) { _ in }.task { flow.asksAboutRemoving = asks }
    }

    private func side(_ id: String, _ devices: [SyncDevice]) -> KeyringSide {
        // What isn't read before recovering isn't shown.
        let unread = devices.map { SyncDevice(id: $0.id, name: $0.name, kind: $0.kind, isThisDevice: false, addedAt: $0.addedAt, lastSynced: nil) }
        return KeyringSide(id: id, changedAt: now - 86400, devices: unread, onEverySide: Set(unread.map(\.id)))
    }
}
#endif
