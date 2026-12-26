#if canImport(SwiftUI)
import SwiftUI
import SyncKit

/// Turns sync off on this device.
struct TurnOffView: View {
    let model: SyncModel
    let close: @MainActor (Bool) -> Void
    @State private var flow: TurnOffFlow

    init(model: SyncModel, flow: TurnOffFlow? = nil, close: @escaping @MainActor (Bool) -> Void) {
        (self.model, self.close) = (model, close)
        _flow = State(initialValue: flow ?? TurnOffFlow(model))
    }

    private var app: SyncAppInfo { model.app }
    private var device: String { model.text.device }
    private var files: String { SyncText.files(flow.filesLeft) }

    var body: some View {
        page
            .sheetTitle("Turn Off Sync")
            .toolbar { CloseButton { flow.cancel(); close(false) } }
            .interactiveDismissDisabled(flow.isWorking || flow.step == .fetching)
            .errorAlert($flow.error)
            .task { if flow.step == .question { await flow.count() } }
            .onChange(of: flow.step) { if flow.step == .done { close(true) } }
            .onDisappear { flow.cancel() }
    }

    @ViewBuilder private var page: some View {
        switch flow.step {
        case .question, .done:
            StepPage(title: "Turn off sync on this \(device)?") {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(points, id: \.symbol) { point in
                        Label { Text(point.text).fixedSize(horizontal: false, vertical: true) } icon: { RowSymbol(name: point.symbol) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .cardBackground()
            } buttons: {
                WideButton(title: "Turn Off Sync", isWorking: flow.isWorking) { Task { await flow.begin() } }.disabled(flow.isWorking)
            }
        case .fetching:
            StepPage(title: "Getting your files", text: "\(files) \(flow.filesLeft == 1 ? "is" : "are") only in \(model.text.there). Sync turns off once \(flow.filesLeft == 1 ? "it’s" : "they’re") on this \(device).") {} buttons: {
                WaitingLine(text: "Keep \(app.name) open")
                WideButton(title: "Turn Off Without Them", isProminent: false) { flow.stopFetching() }
            }
        case .missing:
            StepPage(title: "\(files) \(flow.filesLeft == 1 ? "isn’t" : "aren’t") on this \(device)",
                     text: "If you turn off sync now, you can’t open \(flow.filesLeft == 1 ? "it" : "them") here until you sync again. \(flow.filesLeft == 1 ? "It stays" : "They stay") in \(model.text.there).") {} buttons: {
                WideButton(title: "Get Them First") { flow.fetch() }.disabled(flow.isWorking)
                WideButton(title: "Turn Off Without Them", isProminent: false, isWorking: flow.isWorking) { Task { await flow.turnOffAnyway() } }.disabled(flow.isWorking)
            }
        }
    }

    private var points: [(symbol: String, text: String)] {
        var points = [(symbol: "checkmark.circle", text: "Your \(app.content) \(app.isPlural ? "stay" : "stays") on this \(device).")]
        if flow.isAlone {
            points.append((symbol: model.status.folder == nil ? "icloud" : "folder", text: "Changes no longer go to \(model.text.there). The encrypted copy there stays."))
            points.append((symbol: "key", text: "To sync again, you need your recovery code. No other device can open that copy."))
        } else {
            points.append((symbol: "arrow.triangle.2.circlepath", text: "Changes here no longer reach your other devices, and theirs don’t arrive here."))
            points.append((symbol: "list.bullet", text: "Your other devices go on syncing. They still list this \(device) until you remove it there."))
        }
        if flow.filesLeft > 0 {
            points.append((symbol: "arrow.down.circle", text: "\(files) \(flow.filesLeft == 1 ? "is" : "are") only in \(model.text.there). This \(device) gets \(flow.filesLeft == 1 ? "it" : "them") first."))
        }
        return points
    }
}
#endif
