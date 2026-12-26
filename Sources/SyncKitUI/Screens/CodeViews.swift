#if canImport(SwiftUI)
import SwiftUI
import SyncKit

/// The steps that turn on sync through iCloud. A large library asks first
/// whether there's room for it.
struct TurnOnView: View {
    let model: SyncModel
    let join: () -> Void
    let close: @MainActor (Bool) -> Void
    /// Decided once, so that the page doesn't change under the person.
    @State private var asksAboutRoom: Bool

    init(model: SyncModel, join: @escaping () -> Void, close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.join, self.close) = (model, join, close)
        _asksAboutRoom = State(initialValue: model.asksAboutRoom)
    }

    var body: some View {
        if asksAboutRoom {
            CloudRoomView(model: model, next: { asksAboutRoom = false }, close: close)
        } else {
            NewCodeView(model: model, purpose: .turnOn, join: join, close: close)
        }
    }
}

/// Says how much goes up to iCloud, and asks the person to check that it fits.
struct CloudRoomView: View {
    let model: SyncModel
    let next: () -> Void
    let close: @MainActor (Bool) -> Void

    private var app: SyncAppInfo { model.app }

    /// An app may open only its own page in Settings on an iPhone.
    private var way: String {
        #if os(macOS)
        "See how much is free in System Settings: click your name, then iCloud."
        #else
        "See how much is free in the Settings app: tap your name, then iCloud."
        #endif
    }

    var body: some View {
        StepPage(title: "Is there room in your iCloud?", text: "\(app.name) can’t see how much is free.") {
            VStack(alignment: .leading, spacing: 12) { LabeledContent("Room needed", value: SyncText.size(model.roomNeeded ?? 0)) }
                .padding(16)
                .cardBackground()
            PointsCard(points: [
                ("icloud", "Check your storage", way),
                ("exclamationmark.triangle", "If it doesn’t fit", "Uploads stop, and other apps and your device backups can’t save to iCloud either. Your \(app.content) \(app.isPlural ? "stay" : "stays") safe on this \(model.text.device)."),
            ])
        } buttons: {
            WideButton(title: "Continue", action: next)
            #if os(macOS)
            WideButton(title: "Open System Settings", isProminent: false) { SystemSettings.openCloud() }
            #endif
        }
        .sheetTitle("Turn On Sync")
        .toolbar { CloseButton { close(false) } }
    }
}

/// Shows a new recovery code, and goes on once the person saved it.
struct NewCodeView: View {
    let model: SyncModel
    var join: () -> Void = {}
    /// Called when the current code has to be typed again.
    var typeAgain: () -> Void = {}
    let close: @MainActor (Bool) -> Void
    @State private var flow: NewCodeFlow

    init(model: SyncModel, purpose: NewCodeFlow.Purpose, usesOther: Bool = false, code: RecoveryCode = RecoveryCode(), join: @escaping () -> Void = {}, typeAgain: @escaping () -> Void = {},
         close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.join, self.typeAgain, self.close) = (model, join, typeAgain, close)
        _flow = State(initialValue: NewCodeFlow(model, purpose, usesOther: usesOther, code: code))
    }

    private var app: SyncAppInfo { model.app }

    /// Until sync is on, the place that was used last may still be there.
    private var paper: SyncText { flow.purpose == .turnOn && !flow.usesOther ? SyncText(app: app, device: model.device) : model.text }

    private var title: String {
        switch flow.purpose {
        case .turnOn: "Turn On Sync"
        case .change: "Change the Code"
        case .startOver: "Set Up Sync Again"
        }
    }

    private var action: String {
        switch flow.purpose {
        case .turnOn: "Turn On Sync"
        case .change: "Use the New Code"
        case .startOver: "Set Up Sync Again"
        }
    }

    private var text: String {
        let why = "It’s the only way back to your \(app.content) if you lose all your devices. Nobody can reset it."
        return switch flow.purpose {
        case .turnOn: why
        case .change: "\(why) The old code works until you finish this."
        case .startOver: "\(why) Your other devices stop syncing until you add them again."
        }
    }

    var body: some View {
        StepPage(title: "Save your recovery code", text: text) {
            VStack(spacing: 14) {
                CodeGroups(groups: flow.code.groups, columns: 2)
                HStack(spacing: 10) {
                    Button { RecoveryPaper.copy(flow.code) } label: { Text("Copy").frame(maxWidth: .infinity) }
                    Button { RecoveryPaper.print(flow.code, paper) } label: { Text("Print").frame(maxWidth: .infinity) }
                    // The same as Copy, because sharing has a Copy of its own.
                    ShareLink(item: flow.code.text, subject: Text(RecoveryPaper.title(app)), preview: SharePreview(RecoveryPaper.title(app))) { Text("Share…").frame(maxWidth: .infinity) }
                }
                .buttonStyle(.bordered).fontWeight(.semibold)
            }
            .padding(16)
            .cardBackground()
            Toggle("I’ve saved this code", isOn: $flow.isSaved)
                #if os(macOS)
                .toggleStyle(.checkbox)
                #endif
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .cardBackground()
        } buttons: {
            WideButton(title: action, isWorking: flow.isWorking) { Task { await flow.use() } }.disabled(!flow.canUse)
        }
        .sheetTitle(title)
        .toolbar { CloseButton { close(false) } }
        .interactiveDismissDisabled(flow.isWorking || flow.isSaved)
        .alert("\(paper.yoursFirst) already has a library", isPresented: $flow.foundLibrary) {
            Button("Join Another Device", action: join)
            Button("Keep Them Apart") { Task { await flow.use(besidesOthers: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Join it to have everything in one. Or sync this one apart: the two never mix.") }
        .alert("That didn’t work", isPresented: Binding { flow.error != nil } set: { if !$0 { flow.error = nil } }) {
            Button("OK", role: .cancel) { if flow.isCurrentWrong { typeAgain() } }
        } message: { Text(flow.error ?? "") }
        .onChange(of: flow.isDone) { if flow.isDone { close(true) } }
    }
}

/// When the recovery code was saved, and what to do when it's seen or lost.
struct RecoveryCodeView: View {
    let model: SyncModel
    let close: @MainActor (Bool) -> Void
    @State private var step = Step.overview
    @State private var typed = ""
    @State private var error: String?

    enum Step { case overview, current, new(RecoveryCode), startOver }

    var body: some View {
        switch step {
        case .overview: overview
        case .current:
            StepPage(title: "Enter your current code", text: "It has 8 groups of 4 characters.") {
                CodeField(label: "Recovery code", example: "XXXX XXXX XXXX XXXX …", text: $typed)
            } buttons: {
                WideButton(title: "Continue") {
                    if let code = RecoveryCode(typed) { step = .new(code) } else { error = "That isn’t a whole recovery code. Check it and try again." }
                }
                .disabled(typed.isEmpty)
            }
            .sheetTitle("Change the Code")
            .toolbar { CloseButton { close(false) } }
            .errorAlert($error)
        case .new(let current): NewCodeView(model: model, purpose: .change(from: current), typeAgain: { step = .current }, close: close)
        case .startOver: NewCodeView(model: model, purpose: .startOver, close: close)
        }
    }

    private var overview: some View {
        SheetForm {
            Section {
                LabeledContent("Saved", value: model.status.recoveryCodeSavedAt.map { $0.formatted(date: .long, time: .omitted) } ?? "Yes")
            } footer: { Text("It gets your \(model.app.content) back if you lose all your devices. \(model.app.name) doesn’t keep it, so it can’t show it again.") }
            Section {
                Button("Change the Code…") { step = .current }
            } footer: { Text("If someone may have seen it. You need the current code.") }
            Section {
                Button("Set Up Sync Again…") { step = .startOver }
            } footer: { Text("If you lost it. You get a new code, and add your other devices again.") }
        }
        .sheetTitle("Recovery Code")
        .toolbar { CloseButton(title: "Done") { close(false) } }
    }
}

/// Opens the library with the recovery code.
struct RecoverView: View {
    let model: SyncModel
    let close: @MainActor (Bool) -> Void
    @State private var flow: RecoverFlow

    init(model: SyncModel, flow: RecoverFlow? = nil, close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.close) = (model, close)
        _flow = State(initialValue: flow ?? RecoverFlow(model))
    }

    private var app: SyncAppInfo { model.app }

    var body: some View {
        page
            .sheetTitle("Use Recovery Code")
            .toolbar { CloseButton { flow.cancel(); close(false) } }
            .interactiveDismissDisabled(flow.step == .working || flow.isLooking)
            .errorAlert($flow.error)
            .confirmationDialog("\(model.text.thereFirst) doesn’t show everything yet", isPresented: $flow.isIncomplete, titleVisibility: .visible) {
                Button("Go On Without It", role: .destructive) { flow.recover(acceptingLosses: true) }
                Button("Try Again Later", role: .cancel) {}
            } message: { Text("Some of what your devices wrote is missing. It may arrive in a few minutes. If you go on now, it’s lost.") }
            .onChange(of: flow.step) { if flow.step == .done { close(true) } }
            .onDisappear { flow.cancel() }
    }

    @ViewBuilder private var page: some View {
        switch flow.step {
        case .place: PlacePage(model: model, flow: flow)
        case .noLibrary(let folder): NoLibraryPage(model: model, folder: folder, isWorking: flow.isLooking) { await flow.choose($0) } lookAgain: { await flow.lookAgain() }
        case .signIn(let kind): SameAccountPage(model: model, kind: kind, isWorking: flow.isLooking) { await flow.signIn(server: $0, on: $1) } back: { flow.choosePlace() }
        case .noLibraryIn(let account): NoLibraryInAccountPage(model: model, account: account, isWorking: flow.isLooking) { await flow.signIn(server: $0, on: $1) } lookAgain: { await flow.lookAgain() }
        case .code:
            StepPage(title: "Enter your recovery code", text: "You saved it when you turned on sync. It has 8 groups of 4 characters.") {
                CodeField(label: "Recovery code", example: "XXXX XXXX XXXX XXXX …", text: $flow.typed)
            } buttons: {
                WideButton(title: "Continue", isWorking: flow.isLooking) { Task { await flow.look() } }.disabled(!flow.canContinue)
            }
        case .sides:
            StepPage(title: "Which of these are your devices?", text: "Some of them removed each other, so there are several lists. Pick the one with the devices you still have.") {
                VStack(spacing: 12) {
                    ForEach(flow.sides) { side in
                        Button { Task { await flow.pick(side) } } label: {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(side.devices) { device in
                                    DeviceRow(device: device, detail: side.onEverySide.contains(device.id) || device.isThisDevice ? added(device) : "Has to be added again afterwards", thisDevice: model.text.device)
                                }
                                Text("Changed \(SyncText.moment(side.changedAt, now: model.clock()))").font(.footnote).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(alignment: .trailing) { Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true) }
                            .padding(16)
                            .cardBackground()
                        }
                        .buttonStyle(.plain)
                    }
                }
            } buttons: { EmptyView() }
        case .devices:
            StepPage(title: "Which devices do you still have?", text: "The others are removed. They keep what’s on them, but get nothing new.") {
                VStack(spacing: 0) {
                    ForEach(flow.candidates) { device in
                        Toggle(isOn: Binding { flow.keeping.contains(device.id) } set: { if $0 { flow.keeping.insert(device.id) } else { flow.keeping.remove(device.id) } }) {
                            DeviceRow(device: device, detail: added(device), thisDevice: model.text.device)
                        }
                        #if os(macOS)
                        .toggleStyle(.checkbox)
                        #endif
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        if device.id != flow.candidates.last?.id { Divider().padding(.leading, 16) }
                    }
                }
                .cardBackground()
            } buttons: {
                WideButton(title: "Get My Library Back") { Task { await flow.chooseDevices() } }
                    .confirmationDialog("Remove \(flow.removed.map { "“\($0.name)”" }.formatted(.list(type: .and)))?", isPresented: $flow.asksAboutRemoving, titleVisibility: .visible) {
                        Button(flow.removed.count == 1 ? "Remove It" : "Remove Them", role: .destructive) { Task { await flow.askAboutContents() } }
                        Button("Go Back", role: .cancel) {}
                    } message: {
                        Text(flow.removed.count == 1 ? "You didn’t select it, so it gets nothing new. To sync it again, you have to add it again." : "You didn’t select them, so they get nothing new. To sync them again, you have to add each one again.")
                    }
            }
        case .question(let question): KeepQuestion(model: model, question: question) { flow.recover(keepingEdits: $0) }
        case .working, .done:
            StepPage(title: "Getting your library back", text: "Everything is encrypted again for your devices. That can take a few minutes. If you cancel, nothing has changed.") {} buttons: {
                WaitingLine(text: "Keep \(app.name) open")
            }
        }
    }

    private func added(_ device: SyncDevice) -> String { DeviceView.synced(device, now: model.clock()) }
}

/// Where the library is.
private struct PlacePage: View {
    let model: SyncModel
    let flow: RecoverFlow
    @State private var isPicking = false

    var body: some View {
        StepPage(title: "Where is your library?", text: "It’s where your lost devices synced.") {
            PlaceList(cloud: model.status.foundInCloud(model.app), services: model.status.services, folder: model.status.folderName.map { "With one called “\($0)” in it" }, hasCloud: model.status.hasCloud) {
                Task { await flow.chooseCloud() }
            } chooseService: { flow.choose($0) } chooseFolder: { isPicking = true }
                .disabled(flow.isLooking)
            Text("Choose the place first. Then you enter the recovery code.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } buttons: { if flow.isLooking { WaitingLine(text: "Looking in the folder") } }
            .folderPicker(isPresented: $isPicking) { await flow.choose($0) }
    }
}

/// Settles it when devices removed each other, or when the recovery code was
/// changed on two of them at once.
struct SettleView: View {
    let model: SyncModel
    let close: @MainActor (Bool) -> Void
    @State private var sheet: SyncSheet?
    @State private var asks = false
    @State private var isWorking = false
    @State private var removing: SyncDevice?

    private var device: String { model.text.device }
    private var others: [SyncDevice] { model.status.devices.filter { !$0.isThisDevice } }

    var body: some View {
        SheetForm {
            Section {
                Button("Use Recovery Code…") { sheet = .recover }
            } header: { Text("If two devices removed each other") } footer: { Text("Do it on a device that you still have. You then pick the others.") }
            Section {
                Button("Add a Device…") { sheet = .addDevice }
                ForEach(others) { item in
                    HStack {
                        DeviceRow(device: item, detail: "Added \(SyncText.moment(item.addedAt, now: model.clock()))")
                        Spacer()
                        Button("Remove") { removing = item }.buttonStyle(.borderless)
                    }
                }
                Button("Keep the Code of This \(device)…") { asks = true }.disabled(isWorking)
            } header: { Text("If the recovery code was changed on two at once") } footer: {
                Text("Decide which code you keep, and do this on a device that has it. First add the devices again that have the other code, and remove their old entries. Then keep the code. What only the other devices have is lost.")
            }
            Section {
                Button("Join Another Device…") { sheet = .join }
            } footer: { Text("If you keep the code of another device, join that one from here.") }
        }
        .sheetTitle("Your Devices Don’t Agree")
        .toolbar { CloseButton(title: "Done") { close(false) } }
        .syncSheets(model, $sheet) { if $0 != .addDevice { close(true) } }
        .errorAlert(Binding { model.problem } set: { model.problem = $0 })
        .confirmationDialog("Keep the code of this \(device)?", isPresented: $asks, titleVisibility: .visible) {
            Button("Keep This Code", role: .destructive, action: keep)
        } message: { Text("The other code stops working. Devices that you didn’t add again no longer sync with this \(device).") }
        .confirmationDialog("Remove “\(removing?.name ?? "")”?", isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } }, titleVisibility: .visible, presenting: removing) { item in
            Button("Remove", role: .destructive) { Task { await model.remove(item.id) } }
        } message: { _ in Text("It keeps what’s on it, but gets nothing new.") }
    }

    private func keep() {
        isWorking = true
        Task {
            defer { isWorking = false }
            guard await model.confirmsOwner("Keep the recovery code of this \(device)") else { return }
            if await model.keepThisCode() { close(true) }
        }
    }
}

/// The recovery code outside the app.
@MainActor
enum RecoveryPaper {
    static func title(_ app: SyncAppInfo) -> String { "\(app.name) recovery code" }

    /// What a printed page says.
    static func text(_ code: RecoveryCode, _ words: SyncText) -> String {
        let app = words.app
        let rows = [code.groups.prefix(4), code.groups.suffix(4)].map { $0.joined(separator: "   ") }.joined(separator: "\n\n")
        return "\(title(app))\n\n\(rows)\n\nIf you lose all your devices, install \(app.name) on a new one that \(place(words)), choose Join Another Device, then I Don’t Have Another Device."
    }

    private static func place(_ words: SyncText) -> String {
        if let folder = words.folder { return "can open the folder “\(folder.name)” (\(folder.location))" }
        guard let account = words.service else { return "is signed in to your iCloud" }
        return "can sign in to your \(account.kind.name)" + (account.name.isEmpty ? "" : " (\(account.name))")
    }

    /// Keeps the code off other devices' clipboards, and out of clipboard
    /// managers that follow the usual convention.
    static func copy(_ code: RecoveryCode) {
        #if os(macOS)
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(code.text, forType: .string)
        board.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        #else
        UIPasteboard.general.setItems([["public.utf8-plain-text": code.text]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
        #endif
    }

    static func print(_ code: RecoveryCode, _ words: SyncText) {
        #if os(macOS)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 600))
        view.string = text(code, words)
        view.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        view.textColor = .black
        let operation = NSPrintOperation(view: view)
        operation.jobTitle = "Recovery code"
        operation.run()
        #else
        let controller = UIPrintInteractionController.shared
        let formatter = UISimpleTextPrintFormatter(text: text(code, words))
        formatter.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        formatter.perPageContentInsets = UIEdgeInsets(top: 72, left: 72, bottom: 72, right: 72)
        controller.printFormatter = formatter
        controller.present(animated: true)
        #endif
    }
}
#endif
