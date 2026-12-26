#if canImport(SwiftUI)
import SwiftUI
import SyncKit
import UniformTypeIdentifiers

extension View {
    /// The system's picker for a folder. It belongs to a view of its own,
    /// because a view can have only one.
    func folderPicker(isPresented: Binding<Bool>, picked: @escaping @MainActor (URL) async -> Void) -> some View {
        background {
            Color.clear
                .fileImporter(isPresented: isPresented, allowedContentTypes: [.folder]) { result in
                    // Nothing was picked, then.
                    guard case .success(let folder) = result else { return }
                    // The app may only open it until this returns, unless it
                    // says so here.
                    let isOpen = folder.startAccessingSecurityScopedResource()
                    Task {
                        await picked(folder)
                        if isOpen { folder.stopAccessingSecurityScopedResource() }
                    }
                }
                .fileDialogConfirmationLabel(Text("Choose"))
        }
    }
}

/// A button that lets the person pick a folder.
struct ChooseFolderButton: View {
    var title = "Choose the Folder"
    var isProminent = true
    var isWorking = false
    let picked: @MainActor (URL) async -> Void
    @State private var isPicking = false

    var body: some View {
        WideButton(title: title, isProminent: isProminent, isWorking: isWorking) { isPicking = true }
            .folderPicker(isPresented: $isPicking, picked: picked)
    }
}

/// A folder with where it is.
struct FolderRow: View {
    let name: String
    let location: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(.primary).personal()
                if !location.isEmpty { Text(location).font(.subheadline).foregroundStyle(.secondary).personal() }
            }
        } icon: { RowSymbol(name: "folder") }
    }
}

/// The same on a card of its own in a step.
struct FolderCard: View {
    var label: String?
    let name: String
    let location: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let label { Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary) }
            FolderRow(name: name, location: location)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .cardBackground()
    }
}

/// How much room something takes or has, in a card.
struct RoomRow: View {
    let title: String
    let bytes: Int64

    var body: some View {
        // A labeled content on a Mac keeps the two side by side.
        HStack {
            Text(title)
            Spacer()
            Text(SyncText.size(bytes)).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Lines with a symbol, a title and what it means, on one card.
struct PointsCard: View {
    let points: [(symbol: String, title: String, text: String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(points, id: \.title) { point in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(point.title).fontWeight(.semibold)
                        Text(point.text).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } icon: { RowSymbol(name: point.symbol) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .cardBackground()
    }
}

/// The places that a library can sync through, one row each.
struct PlaceList: View {
    /// What to say below each. Another kind of place gets a row here.
    let cloud: String?
    var services: [ServiceKind] = []
    /// Whether to say what each service needs.
    var explainsServices = false
    let folder: String?
    var hasCloud = true
    let chooseCloud: () -> Void
    var chooseService: (ServiceKind) -> Void = { _ in }
    let chooseFolder: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if hasCloud {
                row("iCloud", cloud, "icloud", action: chooseCloud)
                Divider().padding(.leading, 16)
            }
            ForEach(services, id: \.self) { kind in
                row(kind.name, explainsServices ? Self.detail(kind) : nil, "", kind) { chooseService(kind) }
                Divider().padding(.leading, 16)
            }
            row("A Folder", folder, "folder", action: chooseFolder)
        }
        .cardBackground()
    }

    private static func detail(_ kind: ServiceKind) -> String {
        switch kind {
        case .googleDrive: "With your Google account"
        case .oneDrive: "With your Microsoft account"
        case .nextcloud: "On your own server or a provider’s"
        }
    }

    private func row(_ title: String, _ detail: String?, _ symbol: String, _ service: ServiceKind? = nil, action: @escaping () -> Void) -> some View {
        Row(title: title, detail: detail, symbol: symbol, service: service, action: action).padding(.horizontal, 16).padding(.vertical, 12).frame(minHeight: 44)
    }
}

/// Turns on sync in a place that the person chooses.
struct TurnOnElsewhereView: View {
    let model: SyncModel
    let useCloud: () -> Void
    let join: () -> Void
    let close: @MainActor (Bool) -> Void
    @State private var flow: FolderFlow

    init(model: SyncModel, flow: FolderFlow? = nil, useCloud: @escaping () -> Void, join: @escaping () -> Void, close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.useCloud, self.join, self.close) = (model, useCloud, join, close)
        _flow = State(initialValue: flow ?? FolderFlow(model))
    }

    private var app: SyncAppInfo { model.app }
    private var device: String { model.text.device }

    var body: some View {
        if flow.step == .code {
            NewCodeView(model: model, purpose: .turnOn, usesOther: true, join: join, close: close)
        } else {
            page
                .sheetTitle(title)
                .toolbar { CloseButton { close(false) } }
                .interactiveDismissDisabled(flow.isWorking)
                .errorAlert($flow.error)
        }
    }

    private var title: String {
        switch flow.step {
        case .place, .code: "Turn On Sync"
        case .about, .check, .library: "Use a Folder"
        case .signIn(let kind): kind.name
        case .account(let account), .libraryIn(let account): account.kind.name
        }
    }

    @ViewBuilder private var page: some View {
        switch flow.step {
        case .place:
            StepPage(title: "Where should your \(app.content) sync?", text: "All your devices sync through the same place.") {
                PlaceList(cloud: "Recommended. Nothing to choose on your other devices.", services: model.status.services, explainsServices: true, folder: "In iCloud Drive or another place",
                          hasCloud: model.status.hasCloud, chooseCloud: useCloud, chooseService: { flow.choose($0) }) { flow.chooseFolder() }
                Text("Everything is encrypted before it leaves this \(device). Only your devices can read it.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } buttons: { EmptyView() }
        case .about, .code:
            StepPage(title: "Sync through a folder", text: "You choose the place, such as a folder in iCloud Drive. All your devices need to reach it.") {
                PointsCard(points: [
                    ("lock", "Encrypted first", "The folder holds files that only your devices can read."),
                    ("folder", "Same folder everywhere", "You choose it once on each device."),
                    ("clock", "Mostly while the app is open",
                     model.status.hasCloud ? "iCloud can tell \(app.name) about changes at any time. A folder can’t." : "A folder can’t tell \(app.name) that something changed."),
                    ("exclamationmark.triangle", "Leave its files alone", "If you change or delete them, your other devices may miss something."),
                ])
            } buttons: {
                ChooseFolderButton(title: "Choose a Folder", isWorking: flow.isWorking) { await flow.choose($0) }
                if model.status.hasSeveralPlaces { WideButton(title: "Choose Another Place", isProminent: false) { flow.choosePlace() } }
            }
        case .signIn(let kind): AboutServicePage(model: model, kind: kind, isWorking: flow.isWorking) { await flow.signIn(server: $0, on: $1) } back: { flow.choosePlace() }
        case .account(let account): UseAccountPage(model: model, flow: flow, account: account)
        case .libraryIn(let account):
            StepPage(title: "This account has a library", text: "Another of your devices syncs \(app.name) through it. Join that library from here.") {
                AccountCard(kind: account.kind, name: account.name)
            } buttons: {
                WideButton(title: "Join Another Device", action: join).disabled(flow.isWorking)
                AnotherAccountButton(model: model, account: account, isProminent: false, isWorking: flow.isWorking) { await flow.signIn(server: $0, on: $1) }
            }
        case .check(let folder):
            StepPage(title: "Use this folder?", text: "\(app.name) makes a folder of its own in it, called “\(folder.name)”.") {
                VStack(alignment: .leading, spacing: 12) {
                    FolderRow(name: folder.picked.isEmpty ? folder.place ?? "" : folder.picked, location: folder.picked.isEmpty ? "" : folder.place ?? "")
                    if let bytes = model.status.contents?.bytes {
                        Divider()
                        RoomRow(title: "Room needed", bytes: bytes)
                    }
                }
                .padding(16)
                .cardBackground()
                PointsCard(points: [folder.tellsUploads
                    ? ("checkmark.circle", "\(app.name) can tell when files are uploaded", "So it can free up space on this \(device) later.")
                    : ("exclamationmark.triangle", "\(app.name) can’t tell when files are uploaded", "So every file stays on this \(device), and you have to check yourself that they reach your other devices.")])
            } buttons: {
                WideButton(title: folder.tellsUploads ? "Continue" : "Use It Anyway") { flow.useFolder() }
                ChooseFolderButton(title: "Choose Another Folder", isProminent: false, isWorking: flow.isWorking) { await flow.choose($0) }
            }
        case .library(let folder):
            StepPage(title: "This folder has a library", text: "Another of your devices syncs \(app.name) through it. Join that library from here.") {
                FolderCard(name: folder.name, location: folder.location)
            } buttons: {
                WideButton(title: "Join Another Device", action: join)
                ChooseFolderButton(title: "Choose Another Folder", isProminent: false, isWorking: flow.isWorking) { await flow.choose($0) }
            }
        }
    }
}

/// Asks for the folder that another device syncs through.
struct SameFolderPage: View {
    let model: SyncModel
    /// What the other device said about it.
    let folder: PairingCode.Folder?
    let isWorking: Bool
    let picked: @MainActor (URL) async -> Void

    private var device: String { model.text.device }

    var body: some View {
        StepPage(title: "Choose the same folder", text: "Your other device syncs through \(folder == nil ? "a folder" : "this one"). \(model.app.name) can’t open it until you choose it on this \(device), too.") {
            if let folder { FolderCard(name: folder.name.isEmpty ? folder.place : folder.name, location: folder.name.isEmpty ? "" : folder.place) }
            Text(help).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } buttons: { ChooseFolderButton(isWorking: isWorking, picked: picked) }
    }

    private var help: String {
        let name = model.status.folderName.map { "It has a folder called “\($0)” in it. " } ?? ""
        return name + (folder?.place == SyncFolder.cloudDrive ? "If it isn’t there, check that this \(device) uses the same Apple Account and that iCloud Drive is on."
            : "If it isn’t there, check that this \(device) can reach the place it’s in.")
    }
}

/// The folder that the person picked isn't the one.
struct NoLibraryPage: View {
    let model: SyncModel
    let folder: SyncFolder
    var expected: PairingCode.Folder?
    let isWorking: Bool
    let picked: @MainActor (URL) async -> Void
    let lookAgain: @MainActor () async -> Void

    var body: some View {
        StepPage(title: "No library in this folder", text: "There’s no \(model.app.name) library in it. If you just turned on sync, it may still be on its way.") {
            FolderCard(label: "You chose", name: folder.picked.isEmpty ? folder.place ?? folder.name : folder.picked, location: folder.picked.isEmpty ? "" : folder.place ?? "")
            if let expected {
                FolderCard(label: "Your library is in", name: expected.name.isEmpty ? expected.place : expected.name, location: expected.name.isEmpty ? "" : expected.place)
            }
        } buttons: {
            ChooseFolderButton(title: "Choose Another Folder", isWorking: isWorking, picked: picked)
            WideButton(title: "Look Again", isProminent: false) { Task { await lookAgain() } }.disabled(isWorking)
        }
    }
}

/// Picks the folder again after the app couldn't open it.
struct ReplaceFolderView: View {
    let model: SyncModel
    let close: @MainActor (Bool) -> Void
    @State private var isWorking = false

    var body: some View {
        StepPage(title: "Choose your folder again", text: "Choose the folder that has “\(model.status.folder?.name ?? "")” in it, wherever it is now. If you deleted it, look for it in Recently Deleted first.") {
            if let folder = model.status.folder, !folder.location.isEmpty { FolderCard(label: "It was here", name: folder.name, location: folder.location) }
        } buttons: {
            ChooseFolderButton(isWorking: isWorking) { folder in
                isWorking = true
                if await model.replaceFolder(with: folder) { close(true) }
                isWorking = false
            }
        }
        .sheetTitle("Choose Folder")
        .toolbar { CloseButton { close(false) } }
        .errorAlert(Binding { model.problem } set: { model.problem = $0 })
    }
}

/// The folder on ``SyncView``, while sync is on.
struct FolderSection: View {
    let model: SyncModel
    let folder: SyncFolder

    private var isGone: Bool { model.status.trouble == .folderGone || model.status.transferTrouble == .folderGone }

    var body: some View {
        Section {
            FolderRow(name: folder.name, location: isGone ? "Can’t be opened" : folder.location)
            #if os(macOS)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder.url]) }.disabled(isGone)
            #endif
        } header: { Text("Syncs Through") } footer: { Text(note) }
    }

    private var note: String {
        let app = model.app.name, device = model.text.device
        if model.status.uploads.files > 0, let place = folder.place { return "Files stay on this \(device) until \(place) has them." }
        let tells = folder.tellsUploads || isGone ? "" : "\(app) can’t tell when files are uploaded, so they all stay on this \(device). "
        return "\(tells)Changes arrive mostly while \(app) is open. To use another place, turn off sync and set it up again."
    }
}
#endif
