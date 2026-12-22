import Automerge
import Crypto
import Foundation

/// What SyncKit needs to know about an app.
public struct SyncApp: Sendable {
    /// The app's bundle ID. It names the app in the keyring and salts the
    /// codes, so never change it.
    public let id: String
    let genesis: @Sendable (EntityID) -> Genesis?

    /// - Parameter genesis: the genesis change an entity's document starts
    ///   from, or `nil` for a document that starts empty.
    public init(id: String, genesis: @escaping @Sendable (EntityID) -> Genesis? = { _ in nil }) {
        self.id = id
        self.genesis = genesis
    }
}

/// The containers every copy of a document needs from the start
/// (docs/FORMAT.md, "Inside a document"). Every device builds them with the
/// same change, so two devices that create the document offline share them.
///
/// Never change what an existing name builds: use the next number. Test the
/// ``hash`` against a fixed value.
public struct Genesis: Sendable {
    /// `<kind>/<n>`, such as `month/1`.
    public let name: String
    let build: @Sendable (Document) throws -> Void

    public init(_ name: String, build: @escaping @Sendable (Document) throws -> Void) {
        self.name = name
        self.build = build
    }

    /// A document that holds only this change.
    public func document() throws -> Document {
        let document = Document()
        // The first 16 bytes of SHA-256("j23n-sync/1/genesis/<name>").
        guard let actor = ActorId(data: Data(SHA256.hash(data: SyncFormat.label("genesis/" + name)).prefix(16))) else {
            throw SyncError.damaged("genesis")
        }
        document.actor = actor
        try build(document)
        document.commitWith(message: nil, timestamp: Date(timeIntervalSince1970: 0))
        return document
    }

    /// The change's hash in hexadecimal, for the app's test.
    public func hash() throws -> String { try document().heads().map(\.debugDescription).joined() }
}
