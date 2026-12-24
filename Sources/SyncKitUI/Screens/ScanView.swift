#if os(iOS)
import AVFoundation
import SwiftUI
import VisionKit

/// Reads the code that the other device shows.
struct ScanView: View {
    /// `false` when it isn't a code of this app.
    let use: @MainActor (String) async -> Bool
    let typeInstead: () -> Void
    @State private var canScan: Bool?
    @State private var isOther = false

    /// Without a text for the camera in the app's Info.plist, iOS stops an app
    /// that asks for it.
    static var isPossible: Bool { DataScannerViewController.isSupported && Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil }

    var body: some View {
        StepPage(title: "Scan the code", text: isOther ? "That’s a code from another app." : "Point the camera at the other device.") {
            Group {
                switch canScan {
                case true?:
                    Scanner { text in Task { isOther = await !use(text) } }
                case false?:
                    ContentUnavailableView("The camera isn’t available", systemImage: "camera", description: Text("Allow it in Settings, or type the code."))
                case nil: Color.clear
                }
            }
            .frame(maxWidth: .infinity).frame(height: 380)
            .background(Color.card).clipShape(.rect(cornerRadius: 16))
        } buttons: { WideButton(title: "Type the Code", isProminent: false, action: typeInstead) }
            .task {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                canScan = DataScannerViewController.isAvailable
            }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: @MainActor (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        controller.delegate = context.coordinator
        try? controller.startScanning()
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) { controller.stopScanning() }
    func makeCoordinator() -> Coordinator { Coordinator(found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: @MainActor (String) -> Void
        init(_ found: @escaping @MainActor (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in added { if let text = barcode.payloadStringValue { found(text) } }
        }
    }
}
#endif
