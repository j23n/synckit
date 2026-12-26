#if canImport(SwiftUI)
import SwiftUI
import SyncKit

/// A service's initial. Its logo has rules of its own for where it may be.
struct ServiceTile: View {
    let kind: ServiceKind

    var body: some View {
        Text(verbatim: String(kind.name.prefix(1))).font(.footnote.bold())
            .frame(width: 24, height: 24)
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.secondary, lineWidth: 1.5) }
            .frame(width: 28)
            .accessibilityHidden(true)
    }
}

/// An account at a service.
struct AccountRow: View {
    let kind: ServiceKind
    /// Empty when it isn't known now.
    let name: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.name).foregroundStyle(.primary)
                if !name.isEmpty { Text(name).font(.subheadline).foregroundStyle(.secondary).personal() }
            }
        } icon: { ServiceTile(kind: kind) }
    }
}

/// The same on a card of its own in a step.
struct AccountCard: View {
    var label: String?
    let kind: ServiceKind
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let label { Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary) }
            AccountRow(kind: kind, name: name)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .cardBackground()
    }
}

/// A button that opens the service's own page to sign in.
struct SignInButton: View {
    let model: SyncModel
    let title: String
    var isProminent = true
    let isWorking: Bool
    let signIn: @MainActor (any SignInPage) async -> Void

    var body: some View {
        WideButton(title: title, isProminent: isProminent, isWorking: isWorking) { model.runSignIn { await signIn(SystemSignInPage()) } }
    }
}

/// Where the person's Nextcloud is.
struct ServerField: View {
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Your server’s address").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            TextField("Your server’s address", text: $text, prompt: Text(verbatim: "cloud.example.org"))
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .personal()
                .padding(16)
                .cardBackground(cornerRadius: 14)
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary.opacity(0.6)) }
        }
    }
}

/// Before the person signs in to a service.
struct SignInStep<Content: View>: View {
    let model: SyncModel
    let kind: ServiceKind
    let title: String
    let text: String
    let isWorking: Bool
    /// Called with the address of the person's server, for Nextcloud.
    let signIn: @MainActor (String, any SignInPage) async -> Void
    /// Goes back to the list of places.
    let back: (() -> Void)?
    let content: Content
    @State private var server: String

    /// - Parameter account: the one to sign in to, if it's known.
    init(model: SyncModel, kind: ServiceKind, title: String, text: String, account: String = "", isWorking: Bool,
         signIn: @escaping @MainActor (String, any SignInPage) async -> Void, back: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        (self.model, self.kind, self.title, self.text, self.isWorking, self.signIn, self.back) = (model, kind, title, text, isWorking, signIn, back)
        self.content = content()
        _server = State(initialValue: kind == .nextcloud ? SyncText.server(account) : "")
    }

    var body: some View {
        StepPage(title: title, text: text) {
            if kind == .nextcloud { ServerField(text: $server) }
            content
        } buttons: {
            SignInButton(model: model, title: kind == .nextcloud ? "Sign In" : "Continue to \(kind.company)", isWorking: isWorking) { await signIn(server, $0) }
                .disabled(kind == .nextcloud && server.isEmpty)
            if let back { WideButton(title: "Choose Another Place", isProminent: false, action: back).disabled(isWorking) }
        }
    }
}

/// What a service can and can't do, before the person signs in to it.
struct AboutServicePage: View {
    let model: SyncModel
    let kind: ServiceKind
    let isWorking: Bool
    let signIn: @MainActor (String, any SignInPage) async -> Void
    let back: () -> Void

    private var app: String { model.app.name }

    var body: some View {
        SignInStep(model: model, kind: kind, title: "Sync through \(kind.name)", text: "You sign in on \(kind == .nextcloud ? "your server’s" : "\(kind.company)’s") own page. \(app) never sees your password.",
                   isWorking: isWorking, signIn: signIn, back: back) {
            PointsCard(points: [
                ("lock", "Encrypted first", "\(kind.name) holds files that only your devices can read."),
                ("folder", "A folder of its own", folder),
                ("person", "Same account everywhere", "You sign in once on each device."),
                ("clock", "Mostly while the app is open", clock),
                ("exclamationmark.triangle", "Leave its files alone", "If you change or delete them, your other devices may miss something."),
            ])
        }
    }

    private var clock: String {
        model.status.hasCloud ? "iCloud can tell \(app) about changes at any time. \(kind.name) can’t." : "\(kind.name) can’t tell \(app) that something changed."
    }

    private var folder: String {
        let name = model.status.folderName ?? app
        return switch kind {
        // An app password there opens everything.
        case .nextcloud: "\(app) only uses its folder “\(name)”. Nextcloud can’t limit an app to one folder, so its access covers your other files, too."
        case .googleDrive, .oneDrive: "\(app) keeps everything in its folder “\(name)”. It can’t see your other files."
        }
    }
}

/// Whether to use the account that the person signed in to.
struct UseAccountPage: View {
    let model: SyncModel
    let flow: FolderFlow
    let account: ServiceAccount

    var body: some View {
        StepPage(title: "Use this account?", text: "All your devices sign in to it.") {
            VStack(alignment: .leading, spacing: 12) {
                AccountRow(kind: account.kind, name: account.name)
                if let bytes = model.status.contents?.bytes {
                    Divider()
                    RoomRow(title: "Room needed", bytes: bytes)
                }
                if let left = flow.roomLeft {
                    Divider()
                    RoomRow(title: "Room left", bytes: left)
                }
            }
            .padding(16)
            .cardBackground()
            if flow.isTooSmall {
                PointsCard(points: [("exclamationmark.triangle", "Not everything fits", "What doesn’t fit stays only on this \(model.text.device) until there’s room.")])
            }
        } buttons: {
            WideButton(title: flow.isTooSmall ? "Use It Anyway" : "Continue") { flow.useAccount() }.disabled(flow.isWorking)
            AnotherAccountButton(model: model, account: account, isProminent: false, isWorking: flow.isWorking) { await flow.signIn(server: $0, on: $1) }
        }
    }
}

/// Signs in to another account at the same service, and at the same server.
struct AnotherAccountButton: View {
    let model: SyncModel
    let account: ServiceAccount
    var isProminent = true
    let isWorking: Bool
    let signIn: @MainActor (String, any SignInPage) async -> Void

    var body: some View {
        SignInButton(model: model, title: "Use Another Account", isProminent: isProminent, isWorking: isWorking) {
            await signIn(account.kind == .nextcloud ? SyncText.server(account.name) : "", $0)
        }
    }
}

/// Asks for the account that another device syncs through.
struct SameAccountPage: View {
    let model: SyncModel
    let kind: ServiceKind
    /// What the other device said about it.
    var account: String?
    let isWorking: Bool
    let signIn: @MainActor (String, any SignInPage) async -> Void
    let back: () -> Void

    var body: some View {
        SignInStep(model: model, kind: kind, title: "Sign in to the same account",
                   text: "Your library is in \(account == nil ? "your \(kind.name)" : "this account"). \(model.app.name) can’t open it until you sign in on this \(model.text.device), too.",
                   account: account ?? "", isWorking: isWorking, signIn: signIn, back: account == nil ? back : nil) {
            if let account { AccountCard(kind: kind, name: account) }
        }
    }
}

/// The account that the person signed in to isn't the one.
struct NoLibraryInAccountPage: View {
    let model: SyncModel
    let account: ServiceAccount
    var expected: String?
    let isWorking: Bool
    let signIn: @MainActor (String, any SignInPage) async -> Void
    let lookAgain: @MainActor () async -> Void

    var body: some View {
        StepPage(title: "No library in this account", text: "There’s no \(model.app.name) library in it. If you just turned on sync, it may still be on its way.") {
            AccountCard(label: "You signed in to", kind: account.kind, name: account.name)
            if let expected, expected != account.name { AccountCard(label: "Your library is in", kind: account.kind, name: expected) }
        } buttons: {
            AnotherAccountButton(model: model, account: expected.map { ServiceAccount(kind: account.kind, id: "", name: $0) } ?? account, isWorking: isWorking, signIn: signIn)
            WideButton(title: "Look Again", isProminent: false) { Task { await lookAgain() } }.disabled(isWorking)
        }
    }
}

/// Signs in again after the sign-in ended, or after the server moved.
struct SignInAgainView: View {
    let model: SyncModel
    let close: @MainActor (Bool) -> Void
    @State private var isWorking = false
    // As they were when it opened. Both can change before it closes.
    private let account: ServiceAccount
    @State private var isMoved: Bool

    init(model: SyncModel, close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.close) = (model, close)
        account = model.status.service ?? ServiceAccount(kind: .googleDrive, id: "", name: "")
        _isMoved = State(initialValue: model.status.trouble != .needsSignIn && model.status.transferTrouble != .needsSignIn)
    }

    var body: some View {
        SignInStep(model: model, kind: account.kind, title: isMoved ? "Where is your server now?" : "Sign in again",
                   text: isMoved ? "Type its address and sign in. Your library has to be there." : "Use the account that your library is in.",
                   account: account.name, isWorking: isWorking) { server, page in
            isWorking = true
            if await model.signInAgain(server: server, on: page) { close(true) }
            isWorking = false
        } content: { if !account.name.isEmpty { AccountCard(kind: account.kind, name: account.name) } }
            .sheetTitle(account.kind.name)
            .toolbar { CloseButton { close(false) } }
            .interactiveDismissDisabled(isWorking)
            .errorAlert(Binding { model.problem } set: { model.problem = $0 })
    }
}

/// The account on ``SyncView``, while sync is on.
struct AccountSection: View {
    let model: SyncModel
    let account: ServiceAccount

    var body: some View {
        Section { AccountRow(kind: account.kind, name: account.name) } header: { Text("Syncs Through") } footer: {
            Text("Changes arrive mostly while \(model.app.name) is open. To use another place, turn off sync and set it up again.")
        }
    }
}
#endif
