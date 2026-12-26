#if canImport(SwiftUI)
import CoreImage.CIFilterBuiltins
import SwiftUI
import SyncKit

extension EnvironmentValues {
    /// Whether the shared screens mark codes, and the names of devices and of
    /// what's in the library, as `.privacySensitive()`. Then a redaction for
    /// `.privacy` hides them, such as while the app takes a screenshot for
    /// feedback.
    ///
    /// Turn it off where the app redacts for another reason, such as a button
    /// that hides amounts. The person couldn't read their recovery code then.
    @Entry public var marksSyncDetailsPrivate = true

    /// The color of the cards on a page of the app's: those of ``SyncView``,
    /// ``SyncOfferView`` and ``SyncProgressView``. `nil` for the system's, which
    /// may hardly stand out from a page with a color of its own. On a Mac,
    /// ``SyncView`` ignores it: a form there draws its own cards, which let the
    /// page's color through.
    @Entry public var syncCardColor: Color?

    /// The color of the text on the prominent buttons, which have the app's
    /// tint. `nil` for the system's, which is white. A light tint needs a dark
    /// one.
    @Entry public var syncTextOnTint: Color?

    /// The color behind the steps in the shared sheets. `nil` for the system's.
    /// With it, the cards there have ``syncCardColor`` too, except in a form on
    /// a Mac. The app colors the
    /// page around ``SyncView`` itself.
    @Entry public var syncPageColor: Color?

    /// Whether they're hidden now, for a title that the system draws.
    var hidesPersonal: Bool { marksSyncDetailsPrivate && redactionReasons.contains(.privacy) }
}

private struct Personal: ViewModifier {
    let isPersonal: Bool
    @Environment(\.marksSyncDetailsPrivate) private var isMarked

    func body(content: Content) -> some View { content.privacySensitive(isPersonal && isMarked) }
}

extension View {
    /// A code, or a name that the person chose.
    func personal(_ isPersonal: Bool = true) -> some View { modifier(Personal(isPersonal: isPersonal)) }
}

private struct OnTint: ViewModifier {
    let isProminent: Bool
    @Environment(\.syncTextOnTint) private var color
    @Environment(\.isEnabled) private var isEnabled
    #if os(macOS)
    @Environment(\.appearsActive) private var isActive
    #else
    private let isActive = true
    #endif

    @ViewBuilder func body(content: Content) -> some View {
        // A button without the tint, because it's off or in a window behind
        // others, has the system's color. With it, the color is always set, or
        // the button would take the one that the app sets around the screen.
        if isProminent, isEnabled, let color = color ?? (isActive ? .white : nil) { content.foregroundStyle(color) } else { content }
    }
}

extension View {
    /// The label of a prominent button.
    func onTint(_ isProminent: Bool = true) -> some View { modifier(OnTint(isProminent: isProminent)) }
}

/// One step of a sheet: a title, what goes with it, and its buttons below.
struct StepPage<Content: View, Buttons: View>: View {
    let title: String
    var text: String?
    /// Whether the title and the text name something of the person's.
    var isPersonal = false
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                    if let text { Text(text).foregroundStyle(.secondary) }
                }
                .personal(isPersonal)
                .fixedSize(horizontal: false, vertical: true)
                content
            }
            .frame(maxWidth: 480, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) { buttons }
                .frame(maxWidth: 480)
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, Self.bottomSpace)
                .frame(maxWidth: .infinity)
                .pageBackground()
        }
        .pageBackground()
    }

    /// Below the buttons. An iPhone adds its own space there. A sheet on an iPad
    /// or a Mac doesn't.
    private static var bottomSpace: CGFloat {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? 24 : 12
        #else
        20
        #endif
    }
}

private struct PageBackground: ViewModifier {
    @Environment(\.syncPageColor) private var color

    func body(content: Content) -> some View { content.background(color ?? .page) }
}

private struct CardBackground: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.syncPageColor) private var page
    @Environment(\.syncCardColor) private var card

    func body(content: Content) -> some View { content.background((page == nil ? nil : card) ?? .card, in: .rect(cornerRadius: cornerRadius)) }
}

/// A form in a sheet, in the same colors as a ``StepPage``.
struct SheetForm<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.syncPageColor) private var page
    @Environment(\.syncCardColor) private var card

    var body: some View {
        if let page { form(card).scrollContentBackground(.hidden).background(page) } else { form(nil) }
    }

    private func form(_ card: Color?) -> some View { Form { Group { content }.listRowBackground(card) }.formStyle(.grouped) }
}

extension View {
    /// The page of a sheet.
    func pageBackground() -> some View { modifier(PageBackground()) }

    /// A card on such a page.
    func cardBackground(cornerRadius: CGFloat = 16) -> some View { modifier(CardBackground(cornerRadius: cornerRadius)) }
}

extension Color {
    /// Behind cards and lists.
    static var page: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    /// A card on ``page``.
    static var card: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.primary.opacity(0.05)
        #endif
    }

    /// A group of characters on a ``card``.
    static var chip: Color {
        #if os(iOS)
        page
        #else
        Color.primary.opacity(0.06)
        #endif
    }
}

/// A button as wide as its page.
struct WideButton: View {
    let title: String
    var isProminent = true
    var isWorking = false
    let action: () -> Void

    var body: some View {
        if isProminent { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
    }

    private var button: some View {
        Button(action: action) {
            ZStack {
                Text(title).fontWeight(.semibold).opacity(isWorking ? 0 : 1)
                if isWorking { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity)
            .onTint(isProminent)
        }
        .controlSize(.large)
        .disabled(isWorking)
    }
}

/// A line that says what is being waited for.
struct WaitingLine: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
    }
}

struct FootNote: View {
    let text: String

    var body: some View { Text(text).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity) }
}

/// The six digits that both devices show.
struct NumberCard: View {
    let number: String

    var body: some View {
        Text(verbatim: "\(number.prefix(3)) \(number.dropFirst(3))")
            .font(.system(size: 48, weight: .bold)).monospacedDigit().minimumScaleFactor(0.5).lineLimit(1).personal()
            .frame(maxWidth: .infinity).padding(.vertical, 26)
            .cardBackground()
            .accessibilityElement().accessibilityLabel(number.map(String.init).joined(separator: " "))
    }
}

/// A code in groups of four.
struct CodeGroups: View {
    let groups: [String]
    let columns: Int
    var font = Font.title3

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                Text(verbatim: group).font(font.monospaced().weight(.semibold)).minimumScaleFactor(0.5).lineLimit(1).personal()
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.chip, in: .rect(cornerRadius: 10))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(groups.joined().map(String.init).joined(separator: " "))
    }
}

/// A field for a pairing code or a recovery code. It never changes what the
/// person types: a key that arrives while the text is replaced would land in
/// the wrong place. The groups are shown below it instead.
struct CodeField: View {
    let label: String
    let example: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            TextField(label, text: $text, prompt: Text(verbatim: example), axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...3)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
                .padding(16)
                .cardBackground(cornerRadius: 14)
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary.opacity(0.6)) }
            if let groups = SyncText.codeGroups(text) {
                Text(verbatim: groups).font(.callout.monospaced()).foregroundStyle(.secondary).personal()
                    .padding(.horizontal, 16)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct QRCode: View {
    let content: String

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
                .accessibilityElement().accessibilityLabel("Code for the new device to scan")
        }
    }

    private var image: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        return filter.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }
    }
}

/// The symbol of a row. All are as wide, so that the texts line up.
struct RowSymbol: View {
    let name: String

    var body: some View { Image(systemName: name).frame(width: 28).accessibilityHidden(true) }
}

/// A device in a list.
struct DeviceRow: View {
    let device: SyncDevice
    let detail: String
    var thisDevice = "device"

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.isThisDevice ? "This \(thisDevice)" : device.name.isEmpty ? "A device" : device.name).foregroundStyle(.primary).personal()
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        } icon: { RowSymbol(name: SyncText.symbol(device.kind)) }
    }
}

extension View {
    /// An alert that is there while `error` is.
    func errorAlert(_ error: Binding<String?>) -> some View {
        alert("That didn’t work", isPresented: Binding { error.wrappedValue != nil } set: { if !$0 { error.wrappedValue = nil } }) {
            Button("OK", role: .cancel) {}
        } message: { Text(error.wrappedValue ?? "") }
    }

    /// The sheets behind the shared screens. `closed` is called with one that
    /// did its work.
    func syncSheets(_ model: SyncModel, _ sheet: Binding<SyncSheet?>, closed: @escaping @MainActor (SyncSheet) -> Void = { _ in }) -> some View {
        self.sheet(item: sheet) { shown in
            SheetContent(model: model, sheet: shown) { finished in
                model.cancelSignIn()
                sheet.wrappedValue = nil
                if finished { closed(shown) }
            }
            #if os(macOS)
            .frame(width: 480, height: 600)
            #endif
        }
    }
}

extension View {
    /// Opens the steps that turn on sync, from a button of the app's own.
    /// ``SyncOfferView`` and ``SyncView`` open them by themselves.
    public func syncTurnOnSheet(_ model: SyncModel, isPresented: Binding<Bool>) -> some View {
        modifier(TurnOnSheet(model: model, isPresented: isPresented))
    }
}

private struct TurnOnSheet: ViewModifier {
    let model: SyncModel
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.syncSheets(model, Binding { isPresented ? .turnOn : nil } set: { isPresented = $0 != nil })
    }
}

private struct SheetContent: View {
    let model: SyncModel
    @State var sheet: SyncSheet
    /// Called with whether the sheet did its work.
    let close: @MainActor (Bool) -> Void

    init(model: SyncModel, sheet: SyncSheet, close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.close) = (model, close)
        _sheet = State(initialValue: sheet)
    }

    var body: some View {
        NavigationStack {
            switch sheet {
            case .turnOn: NewCodeView(model: model, purpose: .turnOn, join: { sheet = .join }, close: close)
            case .turnOnElsewhere: TurnOnElsewhereView(model: model, useCloud: { sheet = .turnOn }, join: { sheet = .join }, close: close)
            case .signIn: SignInAgainView(model: model, close: close)
            case .chooseFolder: ReplaceFolderView(model: model, close: close)
            case .turnOff: TurnOffView(model: model, close: close)
            case .join: JoinView(model: model, recover: { sheet = .recover }, close: close)
            case .recover: RecoverView(model: model, close: close)
            case .addDevice: AddDeviceView(model: model, close: close)
            case .settle: SettleView(model: model, close: close)
            case .recoveryCode: RecoveryCodeView(model: model, close: close)
            case .returned: ReturnedView(model: model, close: close)
            case .device(let id): DeviceView(model: model, id: id, close: close)
            }
        }
        // A folder or an account that was only tried is let go of.
        .onDisappear { Task { await model.endTrial() } }
    }
}

/// Cancel or Done, where the system puts them.
struct CloseButton: ToolbarContent {
    var title = "Cancel"
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: title == "Cancel" ? .cancellationAction : .confirmationAction) { Button(title, action: action) }
    }
}

extension View {
    /// The title of a sheet's page.
    func sheetTitle(_ title: String) -> some View {
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}
#endif
