#if canImport(SwiftUI)
import SwiftUI
import SyncKit

/// Lets the person choose whether this device keeps every file, or fetches a
/// large one when it's needed. ``SyncView`` shows it with the size of the
/// library, in the same words in every app.
public struct SyncKeepsFiles {
    let files: String
    let keepsAll: Binding<Bool>
    let freeable: Int64?
    let note: String?
    let freeUp: @MainActor () async throws -> Bool

    /// - Parameters:
    ///   - files: what the app calls them, as a plural: `songs`, `originals`.
    ///   - keepsAll: whether all of them stay here.
    ///   - freeable: how much room deleting them here would give back. `nil`
    ///     when the app can't tell. With 0 there's no button.
    ///   - note: more to know, for the end of the section, such as how much
    ///     doesn't fit on this device. A whole sentence.
    ///   - freeUp: deletes here what other devices and the store have
    ///     (``SyncEngine/evict(_:)``). Returns whether anything went.
    public init(_ files: String, keepsAll: Binding<Bool>, freeable: Int64? = nil, note: String? = nil, freeUp: @escaping @MainActor () async throws -> Bool) {
        (self.files, self.keepsAll, self.freeable, self.note, self.freeUp) = (files, keepsAll, freeable, note, freeUp)
    }
}

/// The section about storage: how much the library takes here, and whether all
/// files stay.
struct StorageSection: View {
    let model: SyncModel
    let keeping: SyncKeepsFiles?
    @State private var asks = false
    @State private var isWorking = false

    private var device: String { model.text.device }

    var body: some View {
        Section {
            SyncStorageRows(model: model)
            if let keeping {
                Toggle("Keep all \(keeping.files) on this \(device)", isOn: keeping.keepsAll)
                if model.isOn, !keeping.keepsAll.wrappedValue, keeping.freeable != 0 { button(keeping) }
            }
        } header: { Text("Storage") } footer: { if let keeping { Text(footer(keeping)) } }
    }

    private func button(_ keeping: SyncKeepsFiles) -> some View {
        Button(keeping.freeable.map { "Free Up \(SyncText.size($0))…" } ?? "Free Up Space…") { asks = true }
            .disabled(isWorking)
            .confirmationDialog("Delete the \(keeping.files) on this \(device)?", isPresented: $asks, titleVisibility: .visible) {
                Button("Free Up Space") { free(keeping) }
            } message: { Text("They stay in \(model.text.there), and each comes back when you need it. You need a connection for that.") }
    }

    private func footer(_ keeping: SyncKeepsFiles) -> String {
        let text = keeping.keepsAll.wrappedValue ? "You never need a connection to open one." : "What’s only on your other devices is downloaded when you need it."
        return keeping.note.map { "\(text) \($0)" } ?? text
    }

    private func free(_ keeping: SyncKeepsFiles) {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                if try await !keeping.freeUp() {
                    model.problem = "There’s nothing to delete yet. A file goes only once it’s in \(model.text.there) and another of your devices knows about it. Open \(model.app.name) there, and try again."
                }
            } catch { model.problem = model.text.text(for: error) }
            await model.measureStorage()
        }
    }
}

/// How sync is, in one or two lines: for a sidebar, or the row of the settings
/// that leads to ``SyncView``. The app puts it in its own button or link.
public struct SyncStatusRow: View {
    private let model: SyncModel

    public init(model: SyncModel) { self.model = model }

    public var body: some View {
        let summary = model.summary
        // A label lines up with the rows around it, in a sidebar too.
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(summary.title)
                if let detail = summary.detail { Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: summary.symbol)
                .foregroundStyle(summary.kind == .needsPerson ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
#endif
