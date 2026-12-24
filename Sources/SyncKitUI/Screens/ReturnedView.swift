#if canImport(SwiftUI)
import SwiftUI
import SyncKit

/// Everything that came back after it was deleted, to keep or delete each.
struct ReturnedView: View {
    let model: SyncModel
    let close: @MainActor (Bool) -> Void
    @State private var deleting: [EntityID]?
    @State private var isWorking = false

    private var items: [ReturnedItem] { model.returnedItems }

    var body: some View {
        Form {
            Section {
                Button("Keep All") { perform(.keepEntities(items.map(\.id))) }
                Button("Delete All…", role: .destructive) { deleting = items.map(\.id) }
            } footer: { Text("What you delete goes from all your devices.") }
            Section {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title ?? "Something without a name")
                            Text(item.text).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .personal()
                        HStack(spacing: 10) {
                            Button("Keep") { perform(.keepEntities([item.id])) }
                            Button("Delete") { perform(.deleteEntities([item.id])) }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(isWorking)
        .sheetTitle("Deleted, but Back")
        .toolbar { CloseButton(title: "Done") { close(false) } }
        .errorAlert(Binding { model.problem } set: { model.problem = $0 })
        .confirmationDialog("Delete all \(deleting?.count.formatted() ?? "")?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }, titleVisibility: .visible, presenting: deleting) { ids in
            Button("Delete All", role: .destructive) { perform(.deleteEntities(ids)) }
        } message: { _ in Text("They go from all your devices.") }
    }

    private func perform(_ step: SyncStep) {
        isWorking = true
        Task {
            await model.perform(step)
            isWorking = false
            if items.isEmpty { close(true) }
        }
    }
}
#endif
