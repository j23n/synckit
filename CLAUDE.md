@.apple-ci/claude/j23n.md

# SyncKit

End-to-end encrypted sync for the j23n apps; the README says what it does and how an app uses it. [docs/FORMAT.md](docs/FORMAT.md) is the specification.

## Rules

- **docs/FORMAT.md and the code say the same.** A change to what goes into the store, or to the rules by which devices read it, changes both in one commit. Until the first app ships with format 1, a change needs no migration. After that, it needs a new format version.
- **Nothing here knows an app.** What an app needs goes into its `SyncApp`, `ObjectStore`, `FolderAccess` or `SecretStore`. What every app needs the same way is here: `KeychainSecretStore`, `CoordinatedFolderAccess`. Check a new idea against three kinds of app: files with natural keys, many small records, and a library of large photos.
- **No cryptography of our own.** Use CryptoKit's API, which swift-crypto has on Linux.
- **No dependencies** besides swift-crypto, automerge-swift and SQLCipher. zlib is the system's.
- **Nothing readable on the disk.** What this device keeps goes into the database or a `BlobFile`, never into a plain file.
- Everything builds and tests on Linux. Apple-only code goes inside `#if canImport(Darwin)`, `#if canImport(CryptoKit)` or `#if canImport(CloudKit)`, and only a Mac checks it: run `tools/ci-macos.sh` there. GitHub's CI starts only by hand.
- **Every step is one transaction** (`Replica.change`), with the objects it sends in the outbox. The app can stop anywhere.
- **What an app shows** is the table in the README. A new field of `SyncReport` or a new error that the person has to act on gets a row there and a card in `SyncCards` in the same commit.
- **`SyncKitUI` has the screens, and the apps don't have their own.** What it says about an app comes from `SyncAppInfo` and `SyncService`. A type there that needs SwiftUI goes into `Screens/`; the steps and the cards build and are tested on Linux. Look at the pictures after changing a screen: `tools/sample.sh pictures <folder>` on a Mac, or GitHub's CI started with `pictures`.
- **The store lies about nothing but shows things late.** Never take a missing object as proof that it was deleted, and never throw a device's edits away because the store lacks something.
- Automerge: never give two different changes the same actor and number (`SyncEngine.actor`). Object IDs of one document mean nothing in another. Don't use `forkAt`: it crashes on some histories in 0.7.2.
- No force unwraps outside tests. Swift 6 language mode, no warnings. Swift Testing.
- `Tests/SyncKitTests/Fixed.swift` holds fixed values of the format's derivations. A test that fails there means the format changed.
- `.apple-ci/claude/` holds a copy of j23n/apple-ci's shared Claude rules (imported above); refresh it with `curl -fsSL https://raw.githubusercontent.com/j23n/apple-ci/main/claude/update.sh | sh`, never by hand.

## Commands

```sh
tools/automerge-linux/setup.sh      # once, on Linux only
swift build && swift test
SYNCKIT_CHAOS=100 swift test --filter Chaos                      # 100 random histories; also Disagreement and Stress
FORK_SEEDS=0..<2000 swift test --filter ForkTests                # the rules for forks alone
SYNCKIT_SEED=6023 SYNCKIT_CHAOS=1 swift test --filter Chaos      # one of them again
```

After a change to the engine, run a few hundred new histories (`SYNCKIT_SEED` picks the first). A failure prints its seed.
