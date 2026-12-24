#if os(macOS)
import SwiftUI
import SyncKit
import Testing
@testable import SyncKitUI

/// A window asks for the smallest size of what's in it.
@MainActor
struct CardSizeTests {
    private func smallest(_ view: some View) -> CGSize { NSHostingController(rootView: view).sizeThatFits(in: .zero) }

    private func model(_ change: (inout SyncStatus) -> Void) -> SyncModel {
        var status = SyncStatus()
        change(&status)
        return SyncModel(app: notes, showing: status, device: "Mac", now: Date())
    }

    @Test func theOfferStaysACard() {
        let size = smallest(SyncOfferView(model: model { $0.contents = SyncContents("3 notes") }))
        #expect(size.width >= 280 && (80..<260).contains(size.height), "\(size)")
    }

    @Test func theProgressStaysACard() {
        let size = smallest(SyncProgressView(model: model { $0.phase = .catchingUp }))
        #expect(size.width >= 280 && (60..<200).contains(size.height), "\(size)")
    }
}
#endif
