#if canImport(SwiftUI)
import SwiftUI
import SyncKit

/// The app's page for sync: what needs the person, whether everything is where
/// it should be, the devices, and the recovery code.
///
/// It's a form, for a page of the settings or of a sidebar. It opens its own
/// sheets.
public struct SyncView<Questions: View, Options: View>: View {
    private let model: SyncModel
    private let questions: Questions
    private let options: Options
    private let showsOptionsWhenOff: Bool
    private let showsStorage: Bool
    private let keeping: SyncKeepsFiles?
    @State private var sheet: SyncSheet?
    @State private var asked: SyncCard.Action?
    @Environment(\.syncCardColor) private var cardColor

    /// - Parameters:
    ///   - questions: the app's own sections above the devices, such as edits
    ///     that contradict each other. Count them in
    ///     ``SyncModel/appQuestions``. A single one can be a ``SyncCard``
    ///     instead (``SyncModel/appCards``).
    ///   - showsOptionsWhenOff: whether `options` are there while sync is off,
    ///     too, at the end of the page.
    ///   - showsStorage: whether the page says how much room the library takes
    ///     on this device. Turn it off in an app that has ``SyncStorageRows`` in
    ///     a section of its own.
    ///   - keeping: whether this device keeps every file, for an app with large
    ///     ones. It's part of the section about storage.
    ///   - options: the app's own sections below the devices.
    public init(model: SyncModel, @ViewBuilder questions: () -> Questions = { EmptyView() }, showsOptionsWhenOff: Bool = false, showsStorage: Bool = true, keeping: SyncKeepsFiles? = nil,
                @ViewBuilder options: () -> Options = { EmptyView() }) {
        self.model = model
        self.showsOptionsWhenOff = showsOptionsWhenOff
        self.showsStorage = showsStorage
        self.keeping = keeping
        self.questions = questions()
        self.options = options()
    }

    private var app: SyncAppInfo { model.app }
    private var device: String { model.text.device }

    public var body: some View {
        Form { Group { sections }.listRowBackground(cardColor) }
        .formStyle(.grouped)
        .navigationTitle("Sync")
        .refreshable { await model.sync() }
        .task { await model.refresh() }
        .syncSheets(model, $sheet)
        .errorAlert(Binding { model.problem } set: { model.problem = $0 })
        .confirmationDialog(asked?.confirmation?.title ?? "", isPresented: Binding { asked != nil } set: { if !$0 { asked = nil } }, titleVisibility: .visible, presenting: asked) { action in
            Button(action.confirmation?.button ?? action.title, role: .destructive) { run(action) }
        } message: { action in Text(action.confirmation?.text ?? "") }
    }

    @ViewBuilder private var sections: some View {
        ForEach(model.cards) { card in CardSection(card: card, perform: perform) }
        ForEach(model.appCards) { card in CardSection(card: card, perform: perform) }
        if !model.status.canSync {
            questions
            noStore
        } else {
            switch model.status.phase {
            case .off: off
            case .removed:
                questions
                recovery
            case .on, .catchingUp: on
            }
        }
        if !model.status.canSync || !model.isOn {
            if showsOptionsWhenOff { options }
            storage
        }
    }

    @ViewBuilder private var storage: some View {
        if showsStorage { StorageSection(model: model, keeping: keeping) }
    }

    private func perform(_ action: SyncCard.Action) {
        if action.confirmation == nil { run(action) } else { asked = action }
    }

    private func run(_ action: SyncCard.Action) {
        switch action.work {
        case .app(let work): work()
        case .step(let step): Task { if let next = await model.perform(step) { sheet = next } }
        }
    }

    // MARK: Off

    @ViewBuilder private var off: some View {
        questions
        if model.status.trouble == .signedOut {
            Section {
                Hero(symbol: "icloud.slash", title: "iCloud isn’t available",
                     text: "Sign in to iCloud on this \(device) to sync. Until then your \(app.content) \(app.isPlural ? "stay" : "stays") here, and everything else works.") {
                    Button { SystemSettings.openCloud() } label: { Text("Open Settings").onTint() }.buttonStyle(.borderedProminent)
                }
            }
            anotherPlace()
        } else if let left = model.status.turnedOff, model.foundLibrary != false {
            Section {
                Hero(symbol: model.text.placeSymbol, title: "Sync is off", text: turnedOffText(left)) {
                    Button { sheet = left == .alone ? .recover : .join } label: { Text(left == .alone ? "Use Recovery Code" : "Join Another Device").onTint() }
                        .buttonStyle(.borderedProminent)
                }
            }
            Section {
                if left == .alone { joinRow } else { recoveryRow }
                Row(title: "Start a New Library", detail: "If you have neither another device nor the code", symbol: "plus") { sheet = model.turnOnSheet }
            }
            anotherPlace("For a new library: ")
        } else {
            Section {
                Hero(symbol: model.status.hasCloud ? "icloud" : model.status.otherSymbol, title: "Sync is off", text: offText) {
                    Button { sheet = model.turnOnSheet } label: { Text("Turn On Sync").onTint() }.buttonStyle(.borderedProminent)
                }
            }
            anotherPlace()
            Section("Already syncing?") {
                joinRow
                recoveryRow
            }
        }
    }

    /// - Parameter purpose: goes before the list of places.
    @ViewBuilder private func anotherPlace(_ purpose: String = "") -> some View {
        if model.status.mayUseFolder, model.status.hasCloud {
            let places = purpose + model.status.otherPlaces
            Section { Row(title: "Use Another Place", detail: places.prefix(1).uppercased() + places.dropFirst(), symbol: model.status.otherSymbol) { sheet = .turnOnElsewhere } }
        }
    }

    private var joinRow: some View {
        Row(title: "Join Another Device", detail: "With a code from that device", symbol: "iphone") { sheet = .join }
    }

    private func turnedOffText(_ left: TurnedOff) -> String {
        let here = "You turned it off on this \(device). Your \(app.content) \(app.isPlural ? "stay" : "stays") here, but changes don’t reach "
        return here + (left == .alone ? "\(model.text.there). To sync again, use your recovery code." : "your other devices. To sync again, join one of them.")
    }

    private var offText: String {
        let size = model.roomNeeded.map { " It needs about \(SyncText.size($0)) of \(model.status.hasCloud ? "your iCloud storage" : "room there")." } ?? ""
        if model.foundLibrary == true, !model.status.staysApart {
            return "\(model.text.yoursFirst) already has a \(app.name) library, and this \(device) isn’t in it. Join it from here. If you turn on sync instead, you have two libraries that don’t mix."
        }
        let place = model.libraryPlace ?? "Your \(app.content) \(app.isOrAre) only on this \(device)."
        return "\(place) Sync brings \(app.itOrThem) to all your devices through \(model.status.hasCloud ? "your iCloud" : model.status.otherPlaces). It’s end-to-end encrypted, so only your devices can read it.\(size)"
    }

    @ViewBuilder private var noStore: some View {
        Section {
            Hero(symbol: "icloud.slash", title: "iCloud isn’t available",
                 text: "This copy of \(app.name) can’t use iCloud, so your \(app.content) \(app.isPlural ? "stay" : "stays") on this \(device). Everything else works.") { EmptyView() }
        }
    }

    private var recovery: some View { Section { recoveryRow } }

    private var recoveryRow: some View {
        Row(title: "Use Recovery Code", detail: "If you have none of your devices", symbol: "key") { sheet = .recover }
    }

    // MARK: On

    @ViewBuilder private var on: some View {
        Section {
            if let headline = model.headline { HeadlineRow(headline: headline) }
            Button("Sync Now") { Task { await model.sync() } }.disabled(model.isSyncing)
        }
        questions
        Section {
            ForEach(model.status.devices) { item in
                Button { sheet = .device(item.id) } label: {
                    HStack {
                        DeviceRow(device: item, detail: synced(item), thisDevice: device)
                        Spacer()
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            Button("Add a Device…") { sheet = .addDevice }
        } header: { Text("Devices") } footer: { Text("Only these devices can read your \(app.content).") }
        if let folder = model.status.folder { FolderSection(model: model, folder: folder) }
        if let account = model.status.service { AccountSection(model: model, account: account) }
        options
        storage
        Section {
            Row(title: "Recovery Code", detail: model.status.recoveryCodeSavedAt.map { "Saved \(SyncText.moment($0, now: model.clock()))" }, symbol: "key") { sheet = .recoveryCode }
        }
        Section {
            Button("Turn Off Sync…", role: .destructive) { sheet = .turnOff }.disabled(model.status.phase != .on)
        }
    }

    private func synced(_ item: SyncDevice) -> String { DeviceView.synced(item, now: model.clock()) }
}

/// How much room the library takes on this device, in all and by kind: rows for
/// a section of a form. ``SyncView`` has them already.
public struct SyncStorageRows: View {
    private let model: SyncModel

    public init(model: SyncModel) { self.model = model }

    public var body: some View {
        LabeledContent("On this \(model.text.device)") {
            if let storage = model.storage { Text(SyncText.size(storage.total)) } else { ProgressView().controlSize(.small) }
        }
        .task(id: model.isSyncing) { await model.measureStorage() }
        ForEach(Array((model.storage?.details ?? []).enumerated()), id: \.offset) { _, part in
            LabeledContent { Text(SyncText.size(part.bytes)) } label: { Text(part.title).foregroundStyle(.secondary) }
        }
    }
}

/// A row that opens something.
struct Row: View {
    let title: String
    let detail: String?
    let symbol: String
    /// Its initial stands in place of the symbol.
    var service: ServiceKind?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                        if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                    }
                } icon: { if let service { ServiceTile(kind: service) } else { RowSymbol(name: symbol) } }
                Spacer()
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// The large first section while sync is off.
private struct Hero<Action: View>: View {
    let symbol: String
    let title: String
    let text: String
    @ViewBuilder let action: Action

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(.tint).accessibilityHidden(true)
            Text(title).font(.title2.bold())
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            action.controlSize(.large).fontWeight(.semibold).padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }
}

private struct HeadlineRow: View {
    let headline: SyncHeadline

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch headline.kind {
                case .good: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .busy: ProgressView().controlSize(.small)
                case .waits where headline.asksPerson: Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                case .waits: Image(systemName: "pause.circle").foregroundStyle(.secondary)
                }
            }
            .font(.title2).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline.title).fontWeight(.semibold)
                if let detail = headline.detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// What a card says, without its buttons.
struct CardText: View {
    let card: SyncCard

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.title3).foregroundStyle(.orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.title).font(.headline).personal()
                Text(card.text).font(.subheadline).foregroundStyle(.secondary).personal()
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CardSection: View {
    let card: SyncCard
    let perform: (SyncCard.Action) -> Void

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                CardText(card: card)
                if !card.actions.isEmpty {
                    // One above the other where they don't fit.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { buttons }
                        VStack(spacing: 10) { buttons }
                    }
                    .fontWeight(.semibold)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private var buttons: some View {
        ForEach(Array(card.actions.enumerated()), id: \.offset) { index, action in
            let button = Button { perform(action) } label: { Text(action.title).lineLimit(1).fixedSize().frame(maxWidth: .infinity).onTint(index == 0) }
            if index == 0 { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
        }
    }
}

/// One device, with a way to remove it.
struct DeviceView: View {
    let model: SyncModel
    let id: String
    let close: @MainActor (Bool) -> Void
    @State private var asks = false
    @State private var isWorking = false
    @Environment(\.hidesPersonal) private var hidesPersonal

    private var device: SyncDevice? { model.status.devices.first { $0.id == id } }

    static func synced(_ device: SyncDevice, now: Date) -> String {
        device.lastSynced.map { "Synced \(SyncText.moment($0, now: now))" } ?? "Added \(SyncText.moment(device.addedAt, now: now))"
    }

    var body: some View {
        SheetForm {
            if let device {
                Section {
                    LabeledContent("Name") { Text(device.name).personal() }
                    LabeledContent("Device", value: SyncText.noun(device.kind))
                    LabeledContent("Added", value: capitalized(SyncText.moment(device.addedAt, now: model.clock())))
                    if let synced = device.lastSynced { LabeledContent("Synced", value: capitalized(SyncText.moment(synced, now: model.clock()))) }
                }
                Section {
                    if !device.isThisDevice { Button("Remove This Device…", role: .destructive) { asks = true }.disabled(isWorking) }
                } footer: {
                    Text(device.isThisDevice ? "To remove this \(model.text.device), open \(model.app.name) on another device."
                        : "It keeps what’s on it, but gets nothing new.")
                }
            }
        }
        .sheetTitle(device?.isThisDevice == true ? "This \(model.text.device)" : hidesPersonal ? "Device" : device?.name ?? "Device")
        .toolbar { CloseButton(title: "Done") { close(false) } }
        .confirmationDialog("Remove “\(device?.name ?? "")”?", isPresented: $asks, titleVisibility: .visible) {
            Button("Remove", role: .destructive, action: remove)
        } message: { Text("It keeps what’s on it, but gets nothing new. What it hasn’t sent yet doesn’t arrive.") }
    }

    private func capitalized(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }

    private func remove() {
        isWorking = true
        Task {
            if await model.remove(id) { close(true) }
            isWorking = false
        }
    }
}
#endif
