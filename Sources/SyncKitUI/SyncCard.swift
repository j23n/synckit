import Foundation
import SyncKit

/// Something at the top of ``SyncView`` that the person has to know or decide.
///
/// SyncKit's own come from ``SyncModel``. An app adds its own with
/// ``SyncModel/appCards``.
public struct SyncCard: Identifiable, Sendable {
    /// One of up to two buttons.
    public struct Action: Sendable {
        /// What to ask first, when it can't be undone.
        public struct Confirmation: Sendable, Equatable {
            public var title: String
            public var text: String
            /// The button that goes on.
            public var button: String

            public init(title: String, text: String, button: String) {
                (self.title, self.text, self.button) = (title, text, button)
            }
        }

        enum Work: Sendable {
            case step(SyncStep)
            case app(@MainActor @Sendable () -> Void)
        }

        public let title: String
        public let confirmation: Confirmation?
        let work: Work

        public init(_ title: String, confirmation: Confirmation? = nil, perform: @escaping @MainActor @Sendable () -> Void) {
            (self.title, self.confirmation, work) = (title, confirmation, .app(perform))
        }

        init(_ title: String, _ step: SyncStep, confirmation: Confirmation? = nil) {
            (self.title, self.confirmation, work) = (title, confirmation, .step(step))
        }

        var step: SyncStep? { if case .step(let step) = work { step } else { nil } }
    }

    public let id: String
    public let title: String
    public let text: String
    /// The first is what the person most likely wants.
    public let actions: [Action]

    public init(id: String, title: String, text: String, actions: [Action] = []) {
        (self.id, self.title, self.text) = (id, title, text)
        self.actions = Array(actions.prefix(2))
    }
}

/// What a button of SyncKit's own cards does.
enum SyncStep: Sendable, Equatable {
    case join, addDevice, settle
    case remove(String), trust(String), keepQuiet(String)
    case startAgain, openCloudSettings, syncNow
    case chooseFolder, waitForUploads, turnOff
    case signIn, manageStorage
    case acknowledgeCode, keepApart(String?)
    case keepEntities([EntityID]), deleteEntities([EntityID]), showReturned
}
