# SyncKit

End-to-end encrypted sync between one person's devices, for j23n's apps. It is a Swift package: each entity is an [Automerge](https://automerge.org) document, large files are blobs, and everything goes through a store that can't read any of it.

> **Unfinished.** Don't use it in an app yet. The storage format can still change, and the design and the code haven't had an outside review. The Keychain store and coordinated access to a folder in iCloud Drive haven't been tried in a shipped app, and the store for CloudKit hasn't been tried with a real account.

[docs/FORMAT.md](docs/FORMAT.md) is the specification: what goes into the store, the cryptography, and the rules by which devices agree.

## What it does

- **Entities:** the app reads and edits Automerge documents by ID, with or without a connection. Edits from several devices merge.
- **Blobs:** photos and other files are encrypted in chunks. Uploads and downloads go on where they stopped. A device can drop its copy and fetch it again.
- **On the device:** the database and the files are encrypted too, with a key in the Keychain.
- **Devices:** a person adds a device with a code and compares a number on both screens, removes one, or gets back in with a recovery code.
- **Deleting:** a deleted entity and its blobs are erased once every device knows.
- **Trouble:** a device can go offline for months, stop at any moment, or go back to a backup, without losing edits.

## Using it

```swift
let engine = try SyncEngine(
    app: SyncApp(id: "com.example.people"),
    folder: applicationSupport.appending(path: "Sync"),   // this device's own copy, encrypted
    store: FolderObjectStore(folder: container, files: CoordinatedFolderAccess(inside: container)),   // where the sealed objects go
    secrets: KeychainSecretStore(service: "com.example.people.sync"),
    deviceName: "Ada's Mac", deviceKind: "mac")

// Works with no connection and before sync is set up.
guard let id = EntityID.random(kind: "person") else { return }
try await engine.edit(id) { try $0.put(obj: .ROOT, key: "name", value: .String("Ada")) }
try await engine.attach(photoFile, to: id, as: "avatar")   // a file or Data

// The first device. Show the code first, and go on once the person saved it.
let code = RecoveryCode()
try await engine.start(savedCode: code, syncs: false)

// From then on: after an edit, when the store changes, and now and then.
let report = try await engine.sync()
for id in report.changed { /* work your own tables out again */ }
try await engine.handled(report)   // until then, every report has them again
try await engine.uploadBlobs()
```

**The first sync** sends the whole library, which can take minutes for a large one. With `syncs: false`, `start` returns before it. The app can read and edit everything meanwhile, and what is edited goes out with the next sync.

**CloudKit.** `CloudKitObjectStore(container:folder:secrets:)` keeps the objects in the person's private iCloud database. Call `subscribe()` once the app has started, and `sync()` when a push arrives. If the person deletes the app's data in iCloud's settings, every sync throws `CloudDataCleared`: ask whether they want to go on, then call `startAgain()`. Do the same when a sync throws `CloudAccountChanged`, because someone else signed in to iCloud on the device.

**Sending files.** `uploadBlobs()` sends the small ones first and several at once, and can run for hours. Into iCloud, up to 100 small ones go in one request. Call it apart from `sync()`, so that edits go out and come in meanwhile.

**Reading everything.** An app that works out what it shows from all its entities when it starts reads them with `readAll(_:_:)`, several at the same time. With thousands of them, one `read(_:_:)` after the other takes many times as long.

**Starting from what the app kept.** Reading everything takes seconds with tens of thousands of entities on a phone. An app that keeps what it worked out takes a `bookmark()` first, reads, writes down both, and calls `forgetTouched(before:)`. At the next start it reads only what `touched(since:)` names, which also names what went. When that returns `nil`, it reads everything. To write it down again later, take a new bookmark first, and read again what was touched since the last one, so that nothing is missed. SyncKit notes these entities only once the app has asked for a bookmark. What the app keeps is as private as the folder, so encrypt it too.

**Reading a file.** `download(_:)` fetches a blob that isn't on the device. `read(_:in:)` returns its content or a part of it, such as for a video player. `export(_:to:)` writes a copy that other apps can read, which the app deletes afterwards. An app that fetches many files by itself, such as all thumbnails, asks `blobsInStore(_:)` first which of them have gone up, and fetches only those. Otherwise a new device spends its time asking for files that another one is still uploading.

**The Keychain.** `KeychainSecretStore(service:)` keeps the keys as `AfterFirstUnlockThisDeviceOnly`, not synchronized, and throws while they can't be read. A `SecretStore` of your own does the same: `read` returns `nil` only when there is no such secret, because the engine takes that as a device that lost its keys. Without the keys, the folder can't be opened, and what hadn't gone out is lost. A Mac build without a provisioning profile may not use that Keychain: a build that isn't signed, and a signed one with no entitlement that needs a profile. The store throws there. When the app has such a build that must work, pass `fallsBackToLoginKeychain: true`, and then in every build of the app: such a build keeps its secrets in the login keychain, which a backup and a new Mac get a copy of. A build with a profile moves what it finds in the login keychain into the device's Keychain, and with the fallback it leaves a note there, so that a build without a profile throws for a secret it can't see and never takes it as missing.

**Backups.** The folder isn't in the device's backups, and its key never leaves the device. So until sync is on, and for what hadn't gone out, the folder is the only copy. An app that keeps its data only here says so, and offers to turn on sync or to export.

**SQLCipher.** It encrypts the folder's database. Show its license (BSD) among the app's acknowledgments. An app that also links the system's SQLite may give SyncKit that one by accident. Then the engine doesn't open, instead of writing a readable file: list SyncKit before `libsqlite3` in the target.

**Adding a device.** The device in the vault shows a `PairingCode` and calls `joinRequest(for:offeredAt:)` every few seconds. The new one calls `requestToJoin(with:keepingEdits:)`, which asks whether what's on it goes into the vault, then `continueJoining(with:)` every few seconds. When `isLikelyMistyped` is true for a code that the person typed, the app asks them to compare it first. Nothing tells a wrong code from a store that shows things late, so after a while the app asks them to check it. Both show a number. When the person says they match, the new device calls `confirmJoining(with:)` and the other one `approve(_:for:offeredAt:)`.

**Who wrote what.** Every Automerge change carries the ID of the device that made it. `SyncEngine.writer(of:)` reads it from a change's actor, and `writer(_:)` gives that device's name, also when it was removed since.

**When a sync throws,** some of it may have been done. Call `unhandledChanges()` then, and when the app starts, for the entities it changed.

**What the app must show** is in ["What an app shows"](#what-an-app-shows), and [`SyncKitUI`](#the-screens) shows it: a row for everything a report or an error says that only the person can act on.

**When something deleted comes back.** `revived` names the entities that one device deleted and another edited without knowing. They stay, so nothing is lost. `revival(of:)` says which devices those were, and `returned()` lists them until the app calls `keep(_:)` or deletes them again, on any device. The app says that the entity is back, and lets the person delete it.

**When devices disagree.** If two devices removed each other, any other device of the vault names both in `heldFor`, and the person removes the lost one there. Without a third device, the person enters the recovery code on one they still have (`recover(with:keeping:keepingEdits:side:acceptingLosses:)`), which keeps everything it has. A new device asks `keyringSides(with:)` first and shows the lists of devices to pick from. If the recovery code was changed on two devices at once, the person adds the other side's devices again, and the app calls `giveUpOtherSides()`.

**When a removed device is back.** The device that removed it may have been removed itself at the same moment, or someone changed the recovery code meanwhile. Then nobody can tell whether it's stolen. `heldFor` names it, and this device sends no edits until the person decides: `remove(_:)` it, or `trust(_:)` it. Several devices may ask, and `trust(_:)` counts only on the device it's called on, for the removals it has seen. If someone removes the device again, `heldFor` names it again.

**When the recovery code is lost.** On a device that's still in the vault, the app syncs, removes the other devices, downloads `blobsElsewhere()`, and calls `start(savedCode:besidesOthers:)` with a new code. That sets up a new vault with everything on the device. The others report `removed`, and the person adds them again with `keepingEdits`, so that what they hadn't sent isn't lost.

**When the person turns sync off.** On a device in the vault, the app syncs, downloads `blobsElsewhere()`, and calls `turnOff()`. The device keeps its library and can go on editing it. The other devices list it until one of them removes it. To sync again, it joins with a code from another device or uses the recovery code, both with `keepingEdits`, and what it changed meanwhile goes along.

**Recovery takes a while.** `recover(with:…)` returns once the whole vault, without the blobs, has gone up again under the new device's name. Show that it's working, and let the person cancel it.

**Stores.** `FolderObjectStore` uses the local file system. For a folder in iCloud Drive, or one that another app keeps in step, pass `CoordinatedFolderAccess(inside:)`, which coordinates access, downloads files first, says in `isUploaded(at:)` whether a file has reached iCloud, and in `isConfirmed(at:)` whether it knows that for certain. Its `inside` is a folder that is there whenever the store can be reached, such as the one the person picked or the app's iCloud container. A `FolderAccess` of your own throws from `listFiles(in:)` when it can't reach the folder, and never returns an empty list then: the engine would take that for a store that lost everything. SyncKit deletes nothing that another object replaces before that one is up. A store of your own does the same with `isStored(_:)`, and one that wraps another passes on `isConfirmed(_:)` too: a device drops its copy of a file only after that. A store that can take several objects in one request says so with `batchLimit()` and `create(_:)` for a list of them. Without the two, each object goes by itself.

**A folder that the person picks.** `SyncPlaceStore(cloud:folderName:reach:defaults:)` is a store that is in iCloud until the person picks a folder, such as one in iCloud Drive. The app's objects get a folder of their own in it, called `folderName`. With `PickedFolderReach()` it keeps a bookmark, finds a folder that was moved, and reads and writes with file coordination. A folder that it can't open throws `ObjectStoreError.unavailable(SyncPlaceStore.folderGone)`, and so does one whose own folder is missing, because it would look like a store that lost everything. A place changes only while the device is in no vault. A new one is on trial until `keep()`. Whether a folder's files say when they're up is in `SyncFolder.tellsUploads`: in one that can't tell, every file stays on the device. `settle()` says what hasn't gone up from the folder, and drops the folder's copies of files that have, because the engine has its own. Nothing tells an app that something in a folder has changed, so it looks every minute while it's in front.

**Google Drive, OneDrive and Nextcloud.** With `services:`, a `SyncPlaceStore` can also be in an account that the person signs in to. SyncKit talks to the three services itself, so an app needs no SDK. `SyncServices` says which ones the app offers:

```swift
let services = SyncServices(
    googleClientID: "123-abc.apps.googleusercontent.com",
    microsoftClientID: "00000000-…", microsoftRedirect: "msauth.com.example.music://auth",
    folder: applicationSupport.appending(path: "Service"),   // the list of files, encrypted
    secrets: secrets, deviceName: "LocalMusic (Ada's Mac)")
let places = SyncPlaceStore(cloud: cloud, folderName: "LocalMusic Sync", reach: PickedFolderReach(), services: services, defaults: .standard)
```

A service without a client ID isn't offered. The IDs aren't secret and can be in git. Nextcloud needs none, and `hasNextcloud: false` leaves it out. The sign-in is kept in the `SecretStore`, and is gone once the place is another one. An account that ends the access throws `ObjectStoreError.unavailable(ServiceObjectStore.signedOut)`, and one without room `ServiceObjectStore.storageFull`. If the app's folder is gone, every sync throws `CloudDataCleared`, as CloudKit does. No service tells an app that something changed, so it looks every minute while it's in front.

- **Google.** Make a project per app in the Google Cloud console and turn on the Google Drive API. Fill in the consent screen with the app's website and privacy policy, and add the scope `drive.file`, which needs no security review. Add an OAuth client of the type iOS with the app's bundle ID. The Mac app uses the same one. Then publish the app: while it's in testing, only listed people can sign in, and each sign-in ends after 7 days.
- **Microsoft.** Register an application in Microsoft Entra, for personal accounts and those of any organization. Add the platform for mobile and desktop applications with the redirect `msauth.<bundle ID>://auth`, and add the delegated permission `Files.ReadWrite.AppFolder`.
- **Nextcloud.** Nothing to register. The person types their server's address, which needs HTTPS. The app gets a password of its own that opens all of their files, and deletes it on the server when sync moves elsewhere.

An app that offers a service names it in its privacy policy. On a Mac, a sandboxed app needs the entitlement for outgoing connections.

The store and the sign-in for Nextcloud were tried with a server of version 35, up to its page to sign in. Google Drive and OneDrive have only been tried with services made up for the tests.

A picked folder hasn't been tried on a device yet: neither iCloud Drive's answers about uploads there, nor whether it can be read in the background.

## What an app shows

SyncKit decides what it can. The rest is in each `SyncReport` and in the errors that `sync()` and the other calls throw, and an app that leaves a row out leaves the person stuck there. Devices are named by ID: `devices()` and `writer(_:)` have their names.

| In a report | What the app does |
| --- | --- |
| `changed` | Works its own tables or files out again, then calls `handled(_:)`. Nothing to show. |
| `revived` | Says that the entity is back and which devices deleted and edited it (`revival(of:)`), with a way to delete it. More than three share one message. `returned()` has them all until then. |
| `tooLarge` | Names the entity, and asks the person to split what it holds and to delete it on each device. |
| `rejected` | Once an object stays there: says that something in the store is damaged or missing. |
| `behind` | Once a device stays there for days: names it, because its changes don't arrive. |
| `quietDevices` | Names the device. After 90 days, offers to remove it. |
| `needsNewerApp` | Asks the person to update the app on this device. |
| `isLeftOut` | Says that this device isn't in the list of devices. If that stays, offers to add it again. |
| `isKeyringDisputed` | Shows the list of devices and says that they disagree about who is in it. Where two removed each other, offers to remove the lost one, or to enter the recovery code. Where the recovery code was changed on two devices at once, asks to add the other side's devices again, then calls `giveUpOtherSides()`. |
| `heldFor` | Asks about each device: `remove(_:)` it or `trust(_:)` it. This device sends no edits until then. |
| `recoveryCodeChanged` | Says that the saved recovery code is void, because another device changed it. |
| `otherVault` | Asks whether another of the person's devices is setting up sync too. If so and `wins` is true, this device joins that one with `keepingEdits`. |
| `isWaitingForKeyring` | Nothing for a moment. If it stays, names the devices in `waitingFor` and offers to remove one, which ends the wait. |
| `unavailable` | Nothing: the objects are tried again. If one stays, says that the store doesn't hand everything over. |

| Thrown | What the app does |
| --- | --- |
| `SyncError.removed` | Says that another device removed this one. The library stays. Offers to join again with a code from another device (`requestToJoin(with:keepingEdits:)`), and to recover. |
| `SyncError.needsNewerApp` | Asks the person to update the app. |
| `SyncError.keyringStalemate` | While syncing: says that the devices disagree, and asks for the recovery code (`recover(with:…)`). While recovering: shows the sides from `keyringSides(with:)`, and recovers with the `side` the person picks. |
| `SyncError.keyringIncomplete` | Says that the store doesn't show the whole list of devices yet, and tries again later: a device of the vault puts it back when it syncs. While recovering, to go on without: recovers with a `side` from `keyringSides(with:)`, if that shows any. |
| `SyncError.incomplete` | While recovering: says that the store doesn't show everything the devices wrote. Tries again later, or asks whether to go on without it (`acceptingLosses`). |
| `SyncError.notOnEverySide` | Names the device, which can't be kept while recovering, and says that it has to be added again afterwards. |
| `SyncError.unreadableCopy` | Says that this device's copy can't be opened and that edits that hadn't gone out are lost with it. Then deletes the folder and joins as a new device. |
| `SyncError.contentLost` | Names the file, and asks to attach it again. |
| `SyncError.tooLarge`, `SyncError.unsound` | Says that the edit wasn't saved, and why. |
| `SyncError.alreadySetUp` | Offers to join the vault that's there. |
| `SyncError.wrongCode`, `SyncError.codeExpired`, `SyncError.untrusted` | Says so where the person entered the code. |
| `SyncError.notUploadedYet` | Says that the file is still on its way from the device that added it, and to open the app there. |
| `SyncError.notReady` | Syncs, then tries again. If it stays, says that this device is still reading what the others have. |
| `SyncError.inUse` | Says that the library is open elsewhere on this device, such as in a second copy of the app. |
| `KeychainSecretStore.Failure` | Tries again later: the Keychain may be locked. Never deletes the folder for it. |
| `CloudDataCleared` | Asks whether to go on with sync, then calls `startAgain()` of the store that threw it: `CloudKitObjectStore`, or `SyncPlaceStore` for a storage service. |
| `CloudAccountChanged` | Asks whether the library should move to the account that is signed in, then calls `startAgain()`. |
| `ObjectStoreError.unavailable` | Says that the other devices can't be reached. Tries again by itself. With `CloudKitObjectStore.storageFull` or `.signedOut` as the reason, only the person can end it: asks them to. With `SyncPlaceStore.folderGone` too: asks them to pick the folder again (`replaceFolder(with:if:)`), or to turn sync off. With `ServiceObjectStore.signedOut`: asks them to sign in to the account again (`replaceService(with:if:)`), or to turn sync off. With `ServiceObjectStore.storageFull`: asks them to make room there. With `ServiceObjectStore.unreachable` for a day, from a Nextcloud server: asks whether it has another address. |
| `SignInError` | Says why the sign-in didn't work, where the person signs in. |

An app that syncs through a folder also shows what `SyncPlaceStore.settle()` returns, and says when it hasn't become less for 2 days.

Every app also shows the devices from `devices()` with a way to remove one, when it last synced, a way to change the recovery code, and a way to turn sync off. Each field and error is documented where it's declared.

## The screens

`SyncKitUI`, the package's second library, has every screen that an app needs for sync, so that all apps look and work the same: the first launch, turning on sync, adding a device, the recovery code, and a card for each row of the tables above. An app writes no text for them.

```swift
struct MusicSync: SyncService {
    let engine: SyncEngine
    let cloud: CloudKitObjectStore?

    func contents() async -> SyncContents? { SyncContents("212 songs and 9 playlists", bytes: 3_800_000_000) }   // nil when there's nothing
    func title(of id: EntityID) async -> String? { /* what the person calls it */ }
    func apply(_ report: SyncReport) async throws { /* work your own tables out again */ }
}

let model = SyncModel(
    app: SyncAppInfo(name: "LocalMusic", tagline: "Your own music, on your own devices", content: "music", isPlural: false),
    service: MusicSync(engine: engine, cloud: cloud))
await model.start()        // once the library is open
model.setActive(true)      // while the app is in front
model.requestSync()        // after an edit, and when a push arrives in front
await model.syncWithFiles()   // when a push arrives in the background, before the app tells the system that it's done
```

| Screen | Where it goes |
| --- | --- |
| `SyncWelcomeView` | The first launch. The app decides when, and never shows it on a device that has something. |
| `SyncOfferView` | Above the library. A card that offers sync once there is something to lose. Not Now hides it for 30 days. While the storage is full, it says so there, and Not Now hides that for 7 days. |
| `SyncProgressView` | Above the library, while a device fetches it. |
| `SyncArrivalView` | In place of the library while `isGettingLibrary`, in an app that shows it only once all of it is there. |
| `SyncView` | A page of the settings or of a sidebar. `wayToSync` tells the person how to find it. |
| `SyncOpeningFailureView` | When `SyncEngine.init` throws. In an app that keeps the library in files of its own, too, set `SyncAppInfo.keepsOwnLibrary`: it then says that only sync doesn't work. |

`badge` counts what needs the person, for a dot on the way to `SyncView`. `headline` is that page's first line, such as “Up to date”, “126 files left to upload”, “2 questions for you” or why the last sync didn't work, and `transfers` has the numbers. `SyncStatusRow` shows how sync is outside that page, in a sidebar or in the settings, and `summary` has its words. Turning on sync takes a moment: the sheet closes as soon as the library is set up, and the first sync goes on without it. `isFirstSync` says so meanwhile. `.syncTurnOnSheet(_:isPresented:)` opens the steps that turn on sync from a button of the app's own. The accent color is the app's `tint`. White text on a light one reads poorly, so the environment's `syncTextOnTint` gives the prominent buttons another color.

**The rules.** The app holds the library, and never asks where to keep it. Sync is off until the person turns it on, and goes through iCloud unless they choose another place. Importing copies files in, as often as the person wants, and has nothing to do with sync.

**The same in every app.** An app has no text, screen or button of its own for what is here. That's how the sync flow stays the same in all of them:

- `SyncWelcomeView` on the first launch, `SyncOfferView` and `SyncProgressView` above the library.
- `SyncStatusRow` in the sidebar and in the settings, and `SyncSummary.pageSymbol` for the way to `SyncView`. `badge` for a dot.
- `SyncOpeningFailureView` when the library can't be opened.
- `keeping` for the files that stay on a device, not a section of its own.
- Colors through `syncPageColor`, `syncCardColor`, `syncTextOnTint` and the `tint` only.
- The same commit of SyncKit.

**What an app adds.** `appCards` are its own cards at the top, each with up to two buttons. `SyncView` takes two groups of sections: `questions` above the devices, counted in `appQuestions`, and `options` below them, which `showsOptionsWhenOff` keeps on the page while sync is off. `ownStorage()` says what the app keeps outside SyncKit's folder ("Storage"). `libraryPlace` says where the library is when it isn't only on this device, such as in iCloud Drive. `SyncAppInfo.takesEditsEarly` is for an app that keeps edits until a joined library has arrived. The environment's `syncCardColor` gives the cards another color than the system's, for a page that has its own. On a Mac, `SyncView` keeps the system's cards, which let the page's color through. `syncPageColor` is the color behind the steps in the sheets, and gives the cards there `syncCardColor` too. `transfers()` says how many files are on their way, in the app's own unit. `failed(_:_:)` tells about each sync or transfer that didn't work, for the app's log. Every method of `SyncService` can be replaced, such as `start(savedCode:besidesOthers:)` in an app that first moves an older library.

**Storage.** `SyncView` says how much room the library takes on this device, whether sync is on or not: SyncKit's folder, and what the app names in `ownStorage()`, such as `[SyncStoragePart("Messages and photos", files: [database, databaseWAL])]`. An app that keeps anything outside that folder names it there, or the size is too small. An app with large files passes `keeping: SyncKeepsFiles("songs", …)`: the section then lets the person choose whether all of them stay on this device, and free up space. An app that shows the size on another page puts `SyncStorageRows` there and passes `showsStorage: false`. It calls `measureStorage()` after the person freed up space. `SyncEngine.localSize()` has the size of SyncKit's folder alone.

**Room in iCloud.** Before sync is on, the screens say how much room the library needs, and from 1 GB on, turning it on asks the person to check their iCloud first. No app can see how much is free there. The size is `SyncContents.bytes`, or else what the library takes on this device. An app gives `bytes` when `ownStorage()` names something that doesn't sync, such as backups.

**Joining.** `joinQuestion()` is asked each time. By default, a device that isn't in a library asks whether to add what it has or to remove it. One that was in it before keeps what it hasn't sent. An app whose library takes the place of what's there answers `.replace` and says what becomes of the old one.

**Turning sync off.** The button is at the bottom of `SyncView`. The steps fetch the files that are only in the store first (`fetchEverything()`), then call `SyncService.turnOff()`. An app replaces that one only if it keeps something of its own about sync. The library stays, and there is nothing to read again.

**Another place than iCloud.** An app that lets the person sync through a folder or a storage service gives the engine a `SyncPlaceStore` and returns it from `SyncService.places`:

```swift
let places = SyncPlaceStore(cloud: cloud, folderName: "LocalMusic Sync", reach: PickedFolderReach(), defaults: .standard)
let engine = try SyncEngine(app: app, folder: folder, store: places, …)
```

`SyncView` then offers another place below Turn On Sync, and the steps let the person pick the folder. Joining does too: a scanned code says which folder it is, and for a typed one the person says where the library is. The services of the `SyncPlaceStore` are in the same list, and the person signs in to them on their own pages, in the system's sheet (`ASWebAuthenticationSession`). The cards and texts speak of the place in use instead of iCloud. `SyncModel.text` has the right words for the app's own messages. Without `places`, the screens never mention another place. [docs/ADOPTING-PLACES.md](docs/ADOPTING-PLACES.md) says step by step what an app changes, also for a build without iCloud. On a Mac, a sandboxed app needs the entitlements for files that the person selects and for app-scoped bookmarks.

**Without iCloud.** A build that isn't signed for iCloud must not make a `CloudKitObjectStore`. It gives the engine a store that always throws `ObjectStoreError.unavailable`, and answers `false` for `hasStore`. A test build can use a `FolderObjectStore` instead. Then `cloud` is `nil` and `hasStore` stays `true`. With a `SyncPlaceStore`, pass `cloud: nil`: `hasStore` is `false` until the person picks a folder. The screens then offer the other places alone, and never iCloud.

**Info.plist.** `NSCameraUsageDescription`, to scan a code on an iPhone or iPad: without it, the person types the code. `NSFaceIDUsageDescription`: changes to the devices and to the recovery code ask for Face ID, Touch ID or the passcode.

**Privacy.** Codes and names are marked `.privacySensitive()`, so a redaction for `.privacy` hides them in a screenshot for feedback. An app that redacts for another reason turns the marks off with the environment's `marksSyncDetailsPrivate`.

**CloudKit's environments.** An app that Xcode installs uses the development environment, and one from TestFlight or the App Store the production one. They never see each other's data. Before the first TestFlight build, sync once from Xcode with a file larger than 200 KB in the library, then choose Deploy Schema Changes in the CloudKit Console.

**Trying it.** `tools/sample.sh open` opens a sample app on a Mac, with two made-up devices side by side. `SyncPicture` has every screen with made-up content, for previews, at any time (`now`). It's in Debug builds only.

## Three kinds of app

| | Entities | Blobs |
| --- | --- | --- |
| A library of files, such as Last Monday | One per file, named by its path (`file:history/2026-12`), so two devices that make the same file edit one document. Records in it are a map by their key, made by a `Genesis`. | None |
| Many small records, such as a personal CRM | One per person, note and reminder, with random names, so each merges and is erased on its own. A link is an entity too. | Avatars and attachments |
| A photo library | One per photo for its metadata, and one per album. An album holds its photos as a map by photo ID, so that adding two at once keeps both. | `original` and `thumbnail` per photo. A phone fetches originals when they're opened and can `evict` them. |

All entities are on every device, so a library's metadata has to fit. Only one engine at a time can open a folder, so a widget reads what the app wrote for it. Every edit to an entity stays in its document's history.

## Build and test

On a Mac, run `swift test`. On Linux, install `zlib1g-dev`, `libsqlcipher-dev` and Rust, run `tools/automerge-linux/setup.sh` once, then `swift test`.

`SYNCKIT_NEXTCLOUD=http://<user>:<password>@<host> swift test --filter RealService` syncs two devices through a real Nextcloud server. It adds and deletes folders in that account, so use one that's only for tests.

`SYNCKIT_CHAOS=100 swift test --filter Chaos` runs 100 random histories, with devices that go offline, go back to a backup and stop at any moment, over a store that shows things late. `--filter KeyringChaos` changes only who is in the vault, once with a stolen device that writes any version it can. `--filter Disagreement` has devices that all remove each other, and `--filter Stress` calls everything at once.
