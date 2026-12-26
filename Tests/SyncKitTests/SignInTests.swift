import Foundation
import Testing
@testable import SyncKit

/// A service's page, on which the person does what `answer` says.
struct FakePage: SignInPage {
    var answer: @Sendable (URL) async throws -> URL

    func open(_ url: URL, callbackScheme: String) async throws -> URL {
        let result = try await answer(url)
        #expect(result.scheme == callbackScheme)
        return result
    }

    /// Signs in to Google or Microsoft. The code is who it is.
    static func signsIn(as person: String) -> FakePage {
        FakePage { url in
            let query = FakeService.query(WebRequest(url: url))
            return try #require(URL(string: (query["redirect_uri"] ?? "") + "?code=\(person)&state=\(query["state"] ?? "")"))
        }
    }

    /// Signs in to Nextcloud, whose page stays open until the app closes it.
    static func signsIn(as person: String, to cloud: FakeNextcloud) -> FakePage {
        FakePage { _ in
            cloud.finishSignIn(as: person)
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
    }
}

@Suite struct SignInTests {
    let google = FakeGoogle(), microsoft = FakeMicrosoft(), cloud = FakeNextcloud()

    @Test func signsInToGoogle() async throws {
        let services = google.services(try temporaryFolder(), MemorySecrets()), seen = Seen()
        let page = FakePage { url in
            seen.url = url
            return try await FakePage.signsIn(as: "anna").answer(url)
        }
        let signedIn = try await services.signIn(to: .googleDrive, on: page)
        #expect(signedIn.account == ServiceAccount(kind: .googleDrive, id: "anna", name: "anna@example.org"))
        let query = FakeService.query(WebRequest(url: try #require(seen.url)))
        #expect(query["scope"] == "openid email https://www.googleapis.com/auth/drive.file")
        #expect(query["redirect_uri"] == "com.googleusercontent.apps.123-abc:/oauth2redirect")
        #expect(query["code_challenge_method"] == "S256" && query["prompt"] == "select_account")
        // The secret of the challenge is only in the second request.
        let form = FakeService.form(try #require(google.requests.first))
        #expect(form["code_verifier"]?.count == 43 && query["code_challenge"] != form["code_verifier"])
        #expect(form["client_secret"] == nil)
    }

    final class Seen: @unchecked Sendable { var url: URL? }

    @Test func signsInToMicrosoftWithAHint() async throws {
        let services = microsoft.services(try temporaryFolder(), MemorySecrets()), seen = Seen()
        let page = FakePage { url in
            seen.url = url
            return try await FakePage.signsIn(as: "anna").answer(url)
        }
        #expect(try await services.signIn(to: .oneDrive, hint: "anna@example.org", on: page).account.id == "anna")
        let query = FakeService.query(WebRequest(url: try #require(seen.url)))
        #expect(query["login_hint"] == "anna@example.org" && query["prompt"] == nil)
        #expect(query["scope"]?.contains("offline_access") == true)
    }

    @Test func saysWhyItDidNotWork() async throws {
        let services = google.services(try temporaryFolder(), MemorySecrets())
        func fails(_ error: SignInError, _ answer: @escaping @Sendable (String, String) -> String) async {
            await #expect(throws: error) {
                try await services.signIn(to: .googleDrive, on: FakePage { url in
                    let query = FakeService.query(WebRequest(url: url))
                    return try #require(URL(string: (query["redirect_uri"] ?? "") + answer(query["state"] ?? "", "")))
                })
            }
        }
        await fails(.refused(.googleDrive)) { state, _ in "?error=access_denied&state=\(state)" }
        await fails(.failed(.googleDrive)) { _, _ in "?code=anna&state=another" }
        await fails(.failed(.googleDrive)) { _, _ in "?code=anna" }
        #expect(google.requests.isEmpty)
        // They unticked the box for files.
        google.grants = "openid https://www.googleapis.com/auth/userinfo.email"
        await fails(.noFiles(.googleDrive)) { state, _ in "?code=anna&state=\(state)" }
    }

    @Test func signsInToNextcloud() async throws {
        let services = cloud.services(try temporaryFolder(), MemorySecrets())
        // It's sent on to another address first.
        let signedIn = try await services.signIn(to: .nextcloud, server: "example.org/", on: FakePage.signsIn(as: "anna", to: cloud))
        #expect(signedIn.account.name == "anna@cloud.example.org")
        #expect(signedIn.credentials.server == "https://cloud.example.org")
        // The email address opens it, but the files are under the user ID.
        #expect(signedIn.credentials.login == "anna@mail.example" && signedIn.credentials.user == "anna")
        #expect(cloud.requests.allSatisfy { $0.url.scheme == "https" })
        #expect(cloud.requests.contains { $0.headers["User-Agent"] == "Notes (Mac)" })
    }

    /// They see that they're in, and close the page before the app does.
    @Test func closingNextcloudsPageAtTheEndIsFine() async throws {
        let services = cloud.services(try temporaryFolder(), MemorySecrets()), cloud = cloud
        let page = FakePage { _ in
            cloud.finishSignIn(as: "anna")
            throw CancellationError()
        }
        #expect(try await services.signIn(to: .nextcloud, server: "cloud.example.org", on: page).account.name == "anna@cloud.example.org")
        await #expect(throws: CancellationError.self) { try await services.signIn(to: .nextcloud, server: "cloud.example.org", on: FakePage { _ in throw CancellationError() }) }
    }

    @Test func nextcloudsAddressIsChecked() async throws {
        #expect(NextcloudSignIn.address(" Cloud.Example.org/ ") == "https://cloud.example.org")
        #expect(NextcloudSignIn.address("https://example.org/nextcloud/index.php/apps/files/?dir=/") == "https://example.org/nextcloud")
        #expect(NextcloudSignIn.address("example.org:8443/cloud/login") == "https://example.org:8443/cloud")
        #expect(NextcloudSignIn.address("http://cloud.example.org") == nil)
        #expect(NextcloudSignIn.address("https://anna:secret@cloud.example.org") == nil)
        #expect(NextcloudSignIn.address("") == nil)
        let services = cloud.services(try temporaryFolder(), MemorySecrets()), page = FakePage { _ in throw CancellationError() }
        await #expect(throws: SignInError.badAddress) { try await services.signIn(to: .nextcloud, server: "http://cloud.example.org", on: page) }
        await #expect(throws: SignInError.noServer) { try await services.signIn(to: .nextcloud, server: "other.example.org", on: page) }
        cloud.isInstalled = false
        await #expect(throws: SignInError.noServer) { try await services.signIn(to: .nextcloud, server: "cloud.example.org", on: page) }
    }

    @Test func onlyWhatHasAClientIsOffered() throws {
        let folder = try temporaryFolder()
        #expect(google.services(folder, MemorySecrets()).available == [.googleDrive, .oneDrive, .nextcloud])
        #expect(SyncServices(folder: folder, secrets: MemorySecrets(), deviceName: "Mac").available == [.nextcloud])
        #expect(SyncServices(googleClientID: "a.b", microsoftClientID: "c", hasNextcloud: false, folder: folder, secrets: MemorySecrets(), deviceName: "Mac").available == [.googleDrive])
    }
}

/// An account as the place that a library syncs through.
@Suite struct ServicePlaceTests {
    let cloud = FakeNextcloud(), google = FakeGoogle(), secrets = MemorySecrets()

    private func places(_ service: FakeService, _ folder: URL, _ defaults: UserDefaults) -> SyncPlaceStore {
        SyncPlaceStore(cloud: MemoryStore(), folderName: "Notes Sync", reach: LocalFolderReach(), services: service.services(folder, secrets), defaults: defaults)
    }

    private func passwords() -> Int { cloud.valid.count }

    private func wait(_ isTrue: () -> Bool) async throws {
        for _ in 0..<500 where !isTrue() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(isTrue())
    }

    @Test func anAccountIsKeptAndFoundAgain() async throws {
        let folder = try temporaryFolder(), defaults = try #require(UserDefaults(suiteName: UUID().uuidString)), one = places(google, folder, defaults)
        let account = try one.tryService(SignedInService(credentials: google.credentials()))
        #expect(one.serviceKind == .googleDrive && one.account == account && one.isOnTrial && !one.isFolder && one.folder == nil)
        try await one.create("log/a/1", Data([1]))
        one.keep()
        // The settings say which service, but not whose account.
        let saved = String(decoding: try #require(defaults.data(forKey: "SyncKit.place")), as: UTF8.self)
        #expect(saved.contains("google-drive") && !saved.contains("anna"))
        let two = places(google, folder, defaults)
        #expect(two.account == account && !two.isOnTrial)
        #expect(try await two.list("") == ["log/a/1"])
        #expect(try await two.settle() == SyncUploads())
    }

    @Test func goingBackForgetsTheAccount() async throws {
        let one = places(cloud, try temporaryFolder(), try #require(UserDefaults(suiteName: UUID().uuidString)))
        try one.tryService(SignedInService(credentials: cloud.credentials()))
        try one.tryService(SignedInService(credentials: cloud.credentials("max")))
        #expect(one.account?.name == "max@cloud.example.org")
        // The first one's password is deleted on the server.
        try await wait { passwords() == 1 }
        one.undo()
        #expect(one.serviceKind == nil && one.account == nil)
        try await wait { passwords() == 0 }
        #expect(try await one.list("").isEmpty)
    }

    @Test func signingInAgainGoesOn() async throws {
        let one = places(cloud, try temporaryFolder(), try #require(UserDefaults(suiteName: UUID().uuidString)))
        try one.tryService(SignedInService(credentials: cloud.credentials()))
        try await one.create("log/a/1", Data([1]))
        one.keep()
        cloud.endAccess()
        await #expect(throws: ObjectStoreError.unavailable(ServiceObjectStore.signedOut)) { try await one.list("") }
        #expect(one.account?.name == "anna@cloud.example.org")
        // Another account only if it has the library.
        #expect(try await !one.replaceService(with: SignedInService(credentials: cloud.credentials("max"))) { _ in false })
        #expect(one.account?.name == "anna@cloud.example.org")
        #expect(try await one.replaceService(with: SignedInService(credentials: cloud.credentials())) { _ in false })
        #expect(try await one.list("") == ["log/a/1"])
    }

    @Test func startsAgainInTheAccount() async throws {
        let one = places(cloud, try temporaryFolder(), try #require(UserDefaults(suiteName: UUID().uuidString)))
        try one.tryService(SignedInService(credentials: cloud.credentials()))
        try await one.create("log/a/1", Data([1]))
        one.keep()
        _ = try await one.list("")
        cloud.room = 42
        #expect(try await one.roomLeft() == 42)
        cloud.removeFolder()
        await #expect(throws: CloudDataCleared.self) { try await one.list("") }
        try await one.startAgain()
        #expect(try await one.list("").isEmpty)
    }

    @Test func theScannedCodeSaysWhichAccount() throws {
        let service = PairingCode.Service(kind: .nextcloud, account: "anna@example.org:8443/cloud")
        let code = PairingCode(app: "a.b", service: service)
        let read = try #require(PairingCode(code.qrContent, app: "a.b"))
        #expect(read == code && read.service == service && read.folder == nil && read.isScanned)
        #expect(PairingCode(code.qrContent.replacingOccurrences(of: "nextcloud", with: "protondrive"), app: "a.b") == nil)
        #expect(PairingCode(code.text, app: "a.b")?.service == nil)
    }
}
