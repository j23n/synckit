# Letting people choose where an app syncs

What an app on SyncKit changes so that its library can sync through iCloud, through a folder that the person picks, or through their account at Google Drive, OneDrive or Nextcloud. The app needs [the shared screens](../README.md#the-screens) for it.

## In every app

1. **Move the pin** to the commit that has `SyncPlaceStore`, the same one in every app. Places change nothing in what goes into the store, and a library that syncs through iCloud stays there. An app that comes from an older commit checks what else changed since.
2. **Give the engine a `SyncPlaceStore`** in place of the `CloudKitObjectStore`:

   ```swift
   let cloud = isSignedForCloud ? CloudKitObjectStore(container: container, folder: folder, secrets: secrets) : nil
   let places = SyncPlaceStore(cloud: cloud, folderName: "LocalMusic Sync", reach: PickedFolderReach(), defaults: .standard)
   let engine = try SyncEngine(app: app, folder: folder, store: places, secrets: secrets, …)
   ```

   `folderName` is the app's name with "Sync" after it. Never change it: every device looks for that name.
3. **Return it from the app's `SyncService`,** as `places`. Return the same `cloud` as `cloud`, which is `nil` without iCloud. Remove an own `hasStore`: the default asks `places`.
4. **Subscribe and register for pushes only when `cloud` isn't `nil`.** No push arrives for a folder. While the app is in front, call `SyncModel.setActive(true)`, and it looks for changes by itself.
5. **On a Mac, add two entitlements** to a sandboxed app: `com.apple.security.files.user-selected.read-write` and `com.apple.security.files.bookmarks.app-scope`. An iPhone or iPad needs none.
6. **Check the app's own texts.** A sentence that says iCloud uses `SyncModel.text`, or says "sync". The privacy page and the README say that a library can go through a folder, too.
7. **Remove a folder choice of the app's own,** with its screens. If people may already sync through it, take their folder over once, before `SyncModel.start()`: call `tryFolder(_:)` with the folder from the old bookmark, then `keep()`. The `folderName` must be the one that the app used.

## Google Drive, OneDrive and Nextcloud

After the steps above, an app adds the services that it wants to offer. Nextcloud works without any registration. Google and Microsoft each want to know the app first (["Google Drive, OneDrive and Nextcloud"](../README.md#using-it) in the README says how).

1. **Make a `SyncServices`** and pass it to the `SyncPlaceStore`:

   ```swift
   let services = SyncServices(
       googleClientID: nil, microsoftClientID: nil, microsoftRedirect: nil,   // each service appears once its ID is here
       folder: applicationSupport.appending(path: "Service"), secrets: secrets, deviceName: "LocalMusic (\(name))")
   let places = SyncPlaceStore(cloud: cloud, folderName: "LocalMusic Sync", reach: PickedFolderReach(), services: services, defaults: .standard)
   ```

   `folder` is one of its own, not the engine's. `secrets` is the engine's `SecretStore`. `deviceName` is what a Nextcloud server calls the device in the person's settings.
2. **Put the client IDs into git** once the owner has them. They aren't secret. Google's looks like `123-abc.apps.googleusercontent.com`, and Microsoft's redirect is `msauth.<bundle ID>://auth`. A build with another bundle ID can keep the app's IDs.
3. **Info.plist needs nothing.** The system's sheet for signing in takes the redirect itself. Don't register its URL scheme.
4. **On a Mac, a sandboxed app needs** `com.apple.security.network.client`.
5. **The privacy page and the README name each service** that the app offers, and say that it only gets encrypted files. For Nextcloud they say that the app's access covers all of the person's files there. Google asks for the address of the privacy page.
6. **An own `startAgain()` of the app's `SyncService`** calls `places.startAgain()` while `places.serviceKind` isn't `nil`. The default does.

The screens and the cards come with SyncKitUI.

## A build without iCloud and pushes

An app can be signed for iCloud and pushes only once its App ID and its container are set up for them. Until then, a build leaves them out, and its library syncs through a folder. The bundle ID and the team stay the same, so the later build with iCloud is the same app, with the same library.

- **Two files of entitlements,** one with iCloud and pushes and one without, and a build setting that picks one:

  ```
  // Tracked. The real app has iCloud.
  APP_CLOUD = YES
  CODE_SIGN_ENTITLEMENTS = App/Config/App-cloud-$(APP_CLOUD).entitlements
  #include? "Local.xcconfig"
  ```

  `APP_CLOUD = NO` goes into the file that git ignores. The defaults in git stay the real app's.
- **What the file without iCloud leaves out:** `com.apple.developer.icloud-services`, `com.apple.developer.icloud-container-identifiers`, `aps-environment` and, on a Mac, `com.apple.developer.aps-environment`. The sandbox, the two entitlements for folders, App Groups and Keychain groups stay.
- **The app asks how it was signed** before it makes a `CloudKitObjectStore`. CloudKit stops an app that isn't signed for it. An app can put the setting into its Info.plist (`<string>$(APP_CLOUD)</string>`) and read it at the start. A build that isn't signed at all counts as `NO`, too.
- **A library in a folder stays there** when a later build has iCloud. To move it, the person turns sync off and sets it up again.
- **The Keychain on a Mac** needs a provisioning profile, which a build signed by a team has when it uses a Keychain group. For a build without one, pass `fallsBackToLoginKeychain: true` to `KeychainSecretStore`, in every build of the app.

**A free Apple ID** can't use iCloud or pushes at all, so whoever builds the app with one needs such a build. The bundle ID and the App Group have to differ then, because one team can't register the ID of another. To the system it's another app, with a library of its own.

## Checking it

- With `APP_CLOUD = NO`, the Sync page says that sync goes through a folder, and never offers iCloud.
- With iCloud, Turn On Sync goes to iCloud, and Use Another Place is below it.
- Turn on sync in a folder on one device, and join from another with a scanned code. The second one asks for the same folder.
- Move the folder. The app finds it, or asks for it with a card.
- Turn on sync through a Nextcloud account and join from another device. Delete the app's password in Nextcloud's settings: a card asks to sign in again.

A picked folder in iCloud Drive hasn't been tried on an iPhone or iPad yet. Google Drive and OneDrive haven't been tried with a real account.
