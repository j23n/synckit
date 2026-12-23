# SyncKit

End-to-end encrypted sync between one person's devices, for j23n's apps. It is a Swift package: each entity is an [Automerge](https://automerge.org) document, large files are blobs, and everything goes through a store that can't read any of it.

> **Unfinished.** Don't use it in an app yet. The storage format can still change, and the design and the code haven't had an outside review. The Keychain store, coordinated access to a folder in iCloud Drive and the store for CloudKit haven't been tried in a shipped app.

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
    store: FolderObjectStore(folder: container),           // where the sealed objects go
    secrets: KeychainSecretStore(service: "com.example.people.sync"),
    deviceName: "Ada's Mac", deviceKind: "mac")

// Works with no connection and before sync is set up.
guard let id = EntityID.random(kind: "person") else { return }
try await engine.edit(id) { try $0.put(obj: .ROOT, key: "name", value: .String("Ada")) }
try await engine.attach(photoFile, to: id, as: "avatar")   // a file or Data

// The first device. Show the code first, and go on once the person saved it.
let code = RecoveryCode()
try await engine.start(savedCode: code)

// From then on: after an edit, when the store changes, and now and then.
let report = try await engine.sync()
for id in report.changed { /* work your own tables out again */ }
try await engine.handled(report)   // until then, every report has them again
try await engine.uploadBlobs()
```

**CloudKit.** `CloudKitObjectStore(container:folder:secrets:)` keeps the objects in the person's private iCloud database. Call `subscribe()` once the app has started, and `sync()` when a push arrives. If the person deletes the app's data in iCloud's settings, every sync throws `CloudDataCleared`: ask whether they want to go on, then call `startAgain()`. Do the same when a sync throws `CloudAccountChanged`, because someone else signed in to iCloud on the device.

**Sending files.** `uploadBlobs()` sends the small ones first and several at once, and can run for hours. Call it apart from `sync()`, so that edits go out and come in meanwhile.

**Reading a file.** `download(_:)` fetches a blob that isn't on the device. `read(_:in:)` returns its content or a part of it, such as for a video player. `export(_:to:)` writes a copy that other apps can read, which the app deletes afterwards.

**The Keychain.** `KeychainSecretStore(service:)` keeps the keys as `AfterFirstUnlockThisDeviceOnly`, not synchronized, and throws while they can't be read. A `SecretStore` of your own does the same: `read` returns `nil` only when there is no such secret, because the engine takes that as a device that lost its keys. Without the keys, the folder can't be opened, and what hadn't gone out is lost. A Mac app that isn't signed by a team may not use that Keychain. Pass `fallsBackToLoginKeychain: true` in tests and Debug builds only, because a backup and a new Mac get a copy of the login keychain.

**Backups.** The folder isn't in the device's backups, and its key never leaves the device. So until sync is on, and for what hadn't gone out, the folder is the only copy. An app that keeps its data only here says so, and offers to turn on sync or to export.

**SQLCipher.** It encrypts the folder's database. Show its license (BSD) among the app's acknowledgments. An app that also links the system's SQLite may give SyncKit that one by accident. Then the engine doesn't open, instead of writing a readable file: list SyncKit before `libsqlite3` in the target.

**Adding a device.** The device in the vault shows a `PairingCode` and calls `joinRequest(for:offeredAt:)` every few seconds. The new one calls `requestToJoin(with:keepingEdits:)`, which asks whether what's on it goes into the vault, then `continueJoining(with:)` every few seconds. Both show a number. When the person says they match, the new device calls `confirmJoining(with:)` and the other one `approve(_:for:offeredAt:)`.

**Who wrote what.** Every Automerge change carries the ID of the device that made it. `SyncEngine.writer(of:)` reads it from a change's actor, and `writer(_:)` gives that device's name, also when it was removed since.

**When a sync throws,** some of it may have been done. Call `unhandledChanges()` then, and when the app starts, for the entities it changed.

**What the app must show:** devices from `devices()` with a way to remove one, `quietDevices`, objects that stay in `rejected` and devices that stay in `behind`, entities that are `tooLarge`, `isLeftOut`, `isKeyringDisputed`, `heldFor`, `recoveryCodeChanged`, `otherVault`, and the errors `keyringStalemate`, `keyringIncomplete`, `notOnEverySide`, `removed`, `needsNewerApp`, `contentLost` and `unreadableCopy`. A report also says when it `needsNewerApp`. Each is documented where it's declared.

**When something deleted comes back.** `revived` names the entities that one device deleted and another edited without knowing. `revival(of:)` says which devices, so the app can ask whether to keep them.

**When devices disagree.** If two devices removed each other, any other device of the vault names both in `heldFor`, and the person removes the lost one there. Without a third device, the person enters the recovery code on one they still have (`recover(with:keeping:keepingEdits:side:acceptingLosses:)`), which keeps everything it has. A new device asks `keyringSides(with:)` first and shows the lists of devices to pick from. If the recovery code was changed on two devices at once, the person adds the other side's devices again, and the app calls `giveUpOtherSides()`.

**When a removed device is back.** The device that removed it may have been removed itself at the same moment, or someone changed the recovery code meanwhile. Then nobody can tell whether it's stolen. `heldFor` names it, and this device sends no edits until the person decides: `remove(_:)` it, or `trust(_:)` it. Several devices may ask, and `trust(_:)` counts only on the device it's called on, for the removals it has seen. If someone removes the device again, `heldFor` names it again.

**When the recovery code is lost.** On a device that's still in the vault, the app syncs, removes the other devices, downloads `blobsElsewhere()`, and calls `start(savedCode:besidesOthers:)` with a new code. That sets up a new vault with everything on the device. The others report `removed`, and the person adds them again with `keepingEdits`, so that what they hadn't sent isn't lost.

**Recovery takes a while.** `recover(with:…)` returns once the whole vault, without the blobs, has gone up again under the new device's name. Show that it's working, and let the person cancel it.

**Stores.** `FolderObjectStore` uses the local file system. For a folder in iCloud Drive, or one that another app keeps in step, pass `CoordinatedFolderAccess(inside:)`, which coordinates access, downloads files first, and says in `isUploaded(at:)` whether a file has reached iCloud. Its `inside` is a folder that is there whenever the store can be reached, such as the one the person picked or the app's iCloud container. A `FolderAccess` of your own throws from `listFiles(in:)` when it can't reach the folder, and never returns an empty list then: the engine would take that for a store that lost everything. SyncKit deletes nothing that another object replaces before that one is up. A store of your own does the same with `isStored(_:)`.

## Three kinds of app

| | Entities | Blobs |
| --- | --- | --- |
| A library of files, such as Last Monday | One per file, named by its path (`file:history/2026-12`), so two devices that make the same file edit one document. Records in it are a map by their key, made by a `Genesis`. | None |
| Many small records, such as a personal CRM | One per person, note and reminder, with random names, so each merges and is erased on its own. A link is an entity too. | Avatars and attachments |
| A photo library | One per photo for its metadata, and one per album. An album holds its photos as a map by photo ID, so that adding two at once keeps both. | `original` and `thumbnail` per photo. A phone fetches originals when they're opened and can `evict` them. |

All entities are on every device, so a library's metadata has to fit. Only one engine at a time can open a folder, so a widget reads what the app wrote for it. Every edit to an entity stays in its document's history.

## Build and test

On a Mac, run `swift test`. On Linux, install `zlib1g-dev`, `libsqlcipher-dev` and Rust, run `tools/automerge-linux/setup.sh` once, then `swift test`.

`SYNCKIT_CHAOS=100 swift test --filter Chaos` runs 100 random histories, with devices that go offline, go back to a backup and stop at any moment, over a store that shows things late. `--filter KeyringChaos` changes only who is in the vault, once with a stolen device that writes any version it can. `--filter Disagreement` has devices that all remove each other, and `--filter Stress` calls everything at once.
