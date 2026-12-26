#if canImport(SwiftUI)
import SwiftUI
import SyncKit

/// Adds this device to the library on another one.
struct JoinView: View {
    let model: SyncModel
    let recover: () -> Void
    let close: @MainActor (Bool) -> Void
    @State private var flow: JoinFlow
    @State private var isScanning = false
    @State private var confirmsRemoving = false

    init(model: SyncModel, flow: JoinFlow? = nil, recover: @escaping () -> Void, close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.recover, self.close) = (model, recover, close)
        _flow = State(initialValue: flow ?? JoinFlow(model))
    }

    private var device: String { model.text.device }

    var body: some View {
        page
            .sheetTitle("Join Another Device")
            .toolbar {
                if flow.step != .joined { CloseButton { cancel() } }
            }
            .interactiveDismissDisabled(flow.step != .code)
            .errorAlert($flow.error)
            .onChange(of: flow.step) { if flow.step == .joined { close(true) } }
            .onDisappear { Task { await flow.cancel() } }
    }

    private func cancel() {
        Task { await flow.cancel() }
        close(false)
    }

    @ViewBuilder private var page: some View {
        switch flow.step {
        case .code:
            #if os(iOS)
            if isScanning {
                ScanView { text in
                    guard await flow.use(text) else { return false }
                    isScanning = false
                    return true
                } typeInstead: { isScanning = false }
            } else { code }
            #else
            code
            #endif
        case .place:
            StepPage(title: "Where does your library sync?", text: "The device that showed the code says so, on its Sync page.") {
                PlaceList(cloud: model.status.foundInCloud(model.app), services: model.status.services, folder: nil, hasCloud: model.status.hasCloud) { Task { await flow.chooseCloud() } } chooseService: { flow.choose($0) } chooseFolder: { flow.chooseFolder() }
                Text("A code that you scan already says it. A typed one is too short for that.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } buttons: { EmptyView() }
        case .folder(let folder): SameFolderPage(model: model, folder: folder, isWorking: flow.isWorking) { await flow.choose($0) }
        case .noLibrary(let folder, let expected):
            NoLibraryPage(model: model, folder: folder, expected: expected, isWorking: flow.isWorking) { await flow.choose($0) } lookAgain: { await flow.lookAgain() }
        case .signIn(let kind, let account): SameAccountPage(model: model, kind: kind, account: account, isWorking: flow.isWorking) { await flow.signIn(server: $0, on: $1) } back: { flow.choosePlace() }
        case .noLibraryIn(let account, let expected):
            NoLibraryInAccountPage(model: model, account: account, expected: expected, isWorking: flow.isWorking) { await flow.signIn(server: $0, on: $1) } lookAgain: { await flow.lookAgain() }
        case .question(let question): KeepQuestion(model: model, question: question) { flow.begin(keepingEdits: $0) }
        case .looking, .joined:
            StepPage(title: "Looking for your other device", text: "Keep the code open there.") {} buttons: { WaitingLine(text: "Waiting for the other device") }
        case .stillLooking(let groups):
            StepPage(title: "Still looking for your other device", text: "Check that it shows this code, and that both devices are online \(same).") {
                CodeGroups(groups: groups, columns: 5, font: .callout)
            } buttons: {
                WaitingLine(text: "Waiting for the other device")
                WideButton(title: "Enter the Code Again", isProminent: false) { flow.enterAgain() }
            }
        case .number(let number):
            StepPage(title: "Same number on both devices?", text: "If it is, nobody else is in between.") { NumberCard(number: number) } buttons: {
                WideButton(title: "It’s the Same") { Task { await flow.confirm() } }
                WideButton(title: "It’s Different", isProminent: false) { Task { await flow.isDifferent() } }
            }
        case .approval:
            StepPage(title: "Now confirm it on the other device", text: "Choose It’s the Same, Add It there.") {} buttons: { WaitingLine(text: "Waiting for the other device") }
        case .different:
            StepPage(title: "This \(device) wasn’t added", text: "Different numbers can mean that someone else used the code. They got nothing. Try again with a new code from the other device.") {} buttons: {
                WideButton(title: "Try Again") { flow.restart() }
            }
        case .refused:
            StepPage(title: "This \(device) wasn’t added", text: "It wasn’t confirmed on the other device. If the numbers were different, someone else may have used the code. They got nothing. Try again with a new code from the other device.") {} buttons: {
                WideButton(title: "Try Again") { flow.restart() }
            }
        }
    }

    private var same: String { model.status.folder != nil ? "and use the same folder" : "with the same \(model.status.service?.kind.name ?? "iCloud") account" }

    private var code: some View {
        StepPage(title: "Get the code", text: "On a device that already syncs, \(model.app.wayToSync), and choose Add a Device.") {
            if canScan { WideButton(title: "Scan the Code") { isScanning = true } }
            CodeField(label: canScan ? "Or type it" : "Type it here", example: "XXXX XXXX XXXX XXXX XXXX", text: $flow.typed)
                .onSubmit { Task { await flow.submit() } }
            WideButton(title: "Continue", isProminent: !canScan, isWorking: flow.isWorking) { Task { await flow.submit() } }.disabled(!flow.canContinue)
        } buttons: {
            Button("I Don’t Have Another Device", action: recover).buttonStyle(.borderless).fontWeight(.semibold).frame(minHeight: 44)
        }
    }

    private var canScan: Bool {
        #if os(iOS)
        ScanView.isPossible
        #else
        false
        #endif
    }
}

/// What to do with what's on this device before it joins or recovers a library.
struct KeepQuestion: View {
    let model: SyncModel
    let question: SyncJoinQuestion
    /// Called with whether it goes into the library.
    let answer: (Bool) -> Void
    @State private var asks = false

    private var device: String { model.text.device }

    var body: some View {
        switch question {
        case .none: EmptyView()
        case .addOrRemove(let contents):
            StepPage(title: "Keep what’s on this \(device)?", text: "It has \(contents.text). You can add them to the library you’re joining.", isPersonal: true) {} buttons: {
                WideButton(title: "Add Them") { answer(true) }
                WideButton(title: "Remove Them from This \(device)", isProminent: false) { asks = true }
                    .confirmationDialog("Remove \(contents.text)?", isPresented: $asks, titleVisibility: .visible) {
                        Button("Remove Them", role: .destructive) { answer(false) }
                    } message: { Text("They’re removed once this \(device) has joined. If they’re nowhere else, they’re lost.") }
            }
        case .replace(let contents, let note):
            StepPage(title: "Replace what’s on this \(device)?", text: "It has \(contents.text). The library you’re joining takes its place. \(note)", isPersonal: true) {} buttons: {
                WideButton(title: "Replace It") { answer(false) }
            }
        }
    }
}

/// Shows a code to a new device, and lets it in.
struct AddDeviceView: View {
    let model: SyncModel
    let close: @MainActor (Bool) -> Void
    @State private var flow: AddDeviceFlow

    init(model: SyncModel, flow: AddDeviceFlow? = nil, close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.close) = (model, close)
        _flow = State(initialValue: flow ?? AddDeviceFlow(model))
    }

    private var app: SyncAppInfo { model.app }

    var body: some View {
        page
            .sheetTitle("Add a Device")
            .toolbar {
                if case .added = flow.step { CloseButton(title: "Done") { close(true) } } else { CloseButton { close(false) } }
            }
            .errorAlert($flow.error)
            .task { if flow.step == nil { await flow.begin() } }
            .onDisappear { Task { await flow.cancel() } }
    }

    @ViewBuilder private var page: some View {
        switch flow.step {
        case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).pageBackground()
        case .code(let code):
            StepPage(title: "Scan this on the new device", text: "Open \(app.name) there and choose Join Another Device.") {
                VStack(spacing: 18) {
                    QRCode(content: code.qrContent).personal().frame(maxWidth: 200).padding(12).background(.white, in: .rect(cornerRadius: 12))
                    VStack(spacing: 8) {
                        Text("Or type this code").font(.subheadline).foregroundStyle(.secondary)
                        CodeGroups(groups: code.groups, columns: 5, font: .callout)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                .cardBackground()
                if let folder = model.status.folder { FolderCard(label: "It also needs this folder", name: folder.name, location: folder.location) }
                if let account = model.status.service { AccountCard(label: "It also needs this account", kind: account.kind, name: account.name) }
            } buttons: {
                WaitingLine(text: "Waiting for the new device")
                FootNote(text: "The code works once, for 10 minutes.")
            }
        case .expired:
            StepPage(title: "The code no longer works", text: "It works once, for 10 minutes.") {} buttons: { WideButton(title: "Show a New Code") { Task { await flow.begin() } } }
        case .number(let new):
            StepPage(title: "“\(new.name)” wants to join", text: "Check that it shows the same number. It can then read all your \(app.content).", isPersonal: true) { NumberCard(number: new.number) } buttons: {
                WideButton(title: "It’s the Same, Add It", isWorking: flow.isWorking) { Task { await flow.approve() } }
                WideButton(title: "It’s Different", isProminent: false) { Task { await flow.begin() } }.disabled(flow.isWorking)
            }
        case .added(let name):
            StepPage(title: "“\(name)” was added", text: "It’s getting your \(app.content) now. Keep \(app.name) open on both until it has everything.", isPersonal: true) {} buttons: {
                WideButton(title: "Done") { close(true) }
            }
        }
    }
}
#endif
