#if canImport(SwiftUI)
import SwiftUI
import SyncKit

/// The first launch: start a library here, or join the one on another device.
///
/// The app decides when to show it, and never on a device that has something.
public struct SyncWelcomeView: View {
    private let model: SyncModel
    private let icon: Image
    private let done: @MainActor () -> Void
    @State private var sheet: SyncSheet?

    /// - Parameters:
    ///   - icon: the app's icon, from its asset catalog.
    ///   - done: called when the person starts a library, or joined one. Then
    ///     ``SyncModel/isOn`` says which.
    public init(model: SyncModel, icon: Image, done: @escaping @MainActor () -> Void) {
        (self.model, self.icon, self.done) = (model, icon, done)
    }

    private var app: SyncAppInfo { model.app }
    private var device: String { model.text.device }
    private var isFound: Bool { model.foundLibrary == true }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    icon.resizable().scaledToFit().frame(width: 112, height: 112).clipShape(.rect(cornerRadius: 26)).padding(.bottom, 6).accessibilityHidden(true)
                    Text(isFound ? "Your \(app.content) \(app.isOrAre) on another device" : app.name)
                        .font(.title.bold()).accessibilityAddTraits(.isHeader)
                    Text(isFound ? "\(model.text.yoursFirst) already has a \(app.name) library. Join it from this \(device)." : app.tagline).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .containerRelativeFrame(.vertical, alignment: .center)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 10) {
                if isFound {
                    WideButton(title: "Join Another Device") { sheet = .join }
                    WideButton(title: "Start a New Library", isProminent: false) {
                        model.keepApart(from: nil)
                        done()
                    }
                } else {
                    WideButton(title: "Get Started", action: done)
                    if model.status.canSync { WideButton(title: "Join Another Device", isProminent: false) { sheet = .join } }
                }
                FootNote(text: note).padding(.top, 8)
            }
            .frame(maxWidth: 360)
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .syncSheets(model, $sheet) { _ in done() }
    }

    private var note: String {
        if isFound { return "A new library doesn’t sync with the other one." }
        let backup = app.isInBackups ? "." : ", and isn’t in its backups."
        return model.status.canSync ? "What you add stays on this \(device) until you turn on sync\(backup)" : "What you add stays on this \(device)\(backup)"
    }
}

extension View {
    /// A card above the app's library.
    ///
    /// A Mac window asks for the smallest size of what's in it. Without a
    /// width, the text would wrap at each word then, and make the card taller
    /// than the window.
    fileprivate func libraryCard() -> some View { modifier(LibraryCard()) }
}

private struct LibraryCard: ViewModifier {
    @Environment(\.syncCardColor) private var color

    func body(content: Content) -> some View {
        content.padding(16)
            .frame(minWidth: 280)
            .background(color ?? .card, in: .rect(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.separator) }
    }
}

/// Offers to turn on sync, once there's something to lose. It shows nothing
/// when there's nothing to offer. Put it above the library's first page.
public struct SyncOfferView: View {
    private let model: SyncModel
    @State private var sheet: SyncSheet?

    public init(model: SyncModel) { self.model = model }

    private var app: SyncAppInfo { model.app }

    public var body: some View {
        // The sheet outlives the card, which goes once sync is on. Without
        // both, there's no view that a stack would leave space for.
        if model.offersSync || model.fullCard != nil || sheet != nil {
            VStack(spacing: 0) { if model.offersSync { card } else if let full = model.fullCard { self.full(full) } }
                .syncSheets(model, $sheet)
        }
    }

    private var text: String {
        let offer = "Sync puts your \(app.content) on your other devices, and an encrypted copy in \(model.status.hasCloud ? "your iCloud" : model.status.otherPlaces)."
        if let place = model.libraryPlace { return "\(place) \(offer)" }
        return app.isInBackups ? offer : offer + " Until then, there’s no backup."
    }

    private func full(_ card: SyncCard) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            CardText(card: card)
            HStack(spacing: 10) {
                if let action = card.actions.first(where: { $0.step != .syncNow }) ?? card.actions.first, let step = action.step {
                    Button { Task { sheet = await model.perform(step) } } label: { Text(action.title).frame(maxWidth: .infinity).onTint() }.buttonStyle(.borderedProminent)
                }
                Button { withAnimation { model.hideFullCard() } } label: { Text("Not Now").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
            }
            .fontWeight(.semibold)
        }
        .libraryCard()
        .accessibilityElement(children: .contain)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: model.status.hasCloud ? "icloud" : model.status.otherSymbol).font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.libraryPlace == nil ? "Only on this \(model.text.device)" : "Sync your \(app.content)").font(.headline)
                    Text(text)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button { sheet = model.turnOnSheet } label: { Text("Turn On Sync").frame(maxWidth: .infinity).onTint() }.buttonStyle(.borderedProminent)
                Button { withAnimation { model.hideOffer() } } label: { Text("Not Now").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
            }
            .fontWeight(.semibold)
        }
        .libraryCard()
        .accessibilityElement(children: .contain)
        .task { await model.measureStorage() }
    }
}

/// How much of the library has arrived, on a device that fetches it. It shows
/// nothing otherwise. Put it above the library's first page.
public struct SyncProgressView: View {
    private let model: SyncModel

    public init(model: SyncModel) { self.model = model }

    public var body: some View {
        if model.isGettingLibrary {
            card(model.app.arrivalNote) { ProgressView().progressViewStyle(.linear) }
        } else if let download = model.status.transfers.download, download.done < download.total {
            card("\(download.done.formatted()) of \(download.total.formatted()) \(download.unit). You can use the app meanwhile.") { ProgressView(value: download.fraction) }
        }
    }

    private func card(_ text: String, @ViewBuilder bar: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Getting your library").font(.headline)
            bar()
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
        .libraryCard()
        .accessibilityElement(children: .combine)
    }
}

/// A whole page while a device that joined is getting the library, for an app
/// that shows nothing before all of it is there. Show it while
/// ``SyncModel/isGettingLibrary``.
public struct SyncArrivalView: View {
    private let model: SyncModel

    public init(model: SyncModel) { self.model = model }

    public var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large).padding(.bottom, 6)
            Text("Getting your library").font(.title2.bold())
            Text(detail).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(32)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var detail: String {
        if case .waits(let reason)? = model.status.trouble { return "\(reason) It’s tried again by itself." }
        if case .other(let reason)? = model.status.trouble { return reason }
        return "Your \(model.app.content) \(model.app.isPlural ? "appear" : "appears") here once everything has arrived. That can take a few minutes."
    }
}

/// When the library on this device can't be opened: `SyncEngine.init` threw.
/// In an app that keeps the library in files of its own, too
/// (``SyncAppInfo/keepsOwnLibrary``), only sync can't, and this can go in place
/// of ``SyncView``.
public struct SyncOpeningFailureView: View {
    private let app: SyncAppInfo
    private let error: any Error
    private let retry: @MainActor () -> Void
    private let startAgain: @MainActor () -> Void
    @State private var asks = false

    /// - Parameters:
    ///   - retry: opens the library again.
    ///   - startAgain: moves the engine's folder aside, for good, and shows the
    ///     first launch again. Offered only after
    ///     ``SyncError/unreadableCopy``.
    public init(app: SyncAppInfo, error: any Error, retry: @escaping @MainActor () -> Void, startAgain: @escaping @MainActor () -> Void) {
        (self.app, self.error, self.retry, self.startAgain) = (app, error, retry, startAgain)
    }

    private var isUnreadable: Bool { error as? SyncError == .unreadableCopy }
    private var device: String { SyncText.deviceNoun }

    private var text: String {
        let reason = SyncText(app: app).text(for: error)
        if app.keepsOwnLibrary {
            return "Your \(app.content) \(app.isOrAre) on this \(device) and \(app.isPlural ? "work" : "works") as usual, but \(app.isPlural ? "don’t" : "doesn’t") sync. \(reason)"
                + (isUnreadable ? " That happens when it was moved from another device." : "")
        }
        return reason + (isUnreadable ? " That happens when it was moved from another device. If you have sync, join again to get your \(app.content) back. What this \(device) hadn’t sent is lost." : "")
    }

    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 44)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(app.keepsOwnLibrary ? "Sync can’t be opened" : "Your library can’t be opened").font(.title2.bold())
            Text(text).foregroundStyle(.secondary)
            VStack(spacing: 10) {
                WideButton(title: "Try Again", action: retry)
                if isUnreadable { WideButton(title: app.keepsOwnLibrary ? "Set Up Sync Again" : "Start Again on This \(device)", isProminent: false) { asks = true } }
            }
            .frame(maxWidth: 360).padding(.top, 10)
        }
        .multilineTextAlignment(.center)
        .padding(32)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog(app.keepsOwnLibrary ? "Set up sync again on this \(device)?" : "Start again without the library that’s here?", isPresented: $asks, titleVisibility: .visible) {
            Button(app.keepsOwnLibrary ? "Set Up Again" : "Start Again", role: .destructive, action: startAgain)
        } message: { Text(app.keepsOwnLibrary ? "Your \(app.content) \(app.isPlural ? "stay" : "stays") here. Then join your other devices again." : "What was only on this \(device) is lost.") }
    }
}
#endif
