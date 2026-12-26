import Foundation

/// How sync is, for anywhere outside ``SyncView``: a sidebar, or the row of the
/// settings that leads to that page. Every app says the same there.
/// `SyncStatusRow` shows it.
public struct SyncSummary: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case off, good, busy, waits
        /// Something on ``SyncView`` waits for the person's answer.
        case needsPerson
    }

    public let kind: Kind
    /// Such as `Up to date`, `Sync is off` or `Sync needs you`.
    public let title: String
    /// Such as `Synced just now`. `nil` when the title says it all.
    public let detail: String?

    /// A system symbol for it.
    public var symbol: String {
        switch kind {
        case .off: "icloud.slash"
        case .good: "checkmark.circle"
        case .busy: SyncSummary.pageSymbol
        case .waits: "pause.circle"
        case .needsPerson: "exclamationmark.circle"
        }
    }

    /// The system symbol for the way to ``SyncView``, such as a tab of the
    /// settings. It names no place, because a library can sync through others
    /// than iCloud.
    public static let pageSymbol = "arrow.triangle.2.circlepath"

    init(_ status: SyncStatus, headline: SyncHeadline?, badge: Int, text: SyncText, hasPlace: Bool) {
        let isOnlyHere = status.contents != nil && status.vaultExists != true && status.turnedOff == nil && !hasPlace
        if badge > 0 {
            // Full storage is worth more than that something needs the person.
            (kind, title, detail) = (.needsPerson, status.isFull ? text.full : "Sync needs you", status.isFull ? headline?.detail : badge == 1 ? "1 question" : "\(badge.formatted()) questions")
        } else if let headline {
            let kind: Kind = switch headline.kind { case .good: .good; case .busy: .busy; case .waits: .waits }
            (self.kind, title, detail) = (kind, headline.title, headline.detail)
        } else {
            (kind, title, detail) = (.off, "Sync is off", isOnlyHere ? "Only on this \(text.device)" : nil)
        }
    }
}
