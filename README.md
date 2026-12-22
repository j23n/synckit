# SyncKit

End-to-end encrypted sync between one person's devices, for j23n's apps. It is a Swift package: each entity is an [Automerge](https://automerge.org) document, large files are blobs, and everything goes through a store that can't read any of it.

> **Unfinished.** Don't use it in an app yet. The storage format can still change, the written specification is missing, and nobody but its author has reviewed it. How devices settle two changes to the device list made at the same moment was recently rewritten, because the first design could split the devices for good. The new rules still need more testing and a review.

## What it does

- **Entities:** the app reads and edits Automerge documents by ID, with or without a connection. Edits from several devices merge.
- **Blobs:** photos and other files are encrypted in chunks. Uploads and downloads go on where they stopped.
- **Devices:** a person adds a device with a code and compares a number on both screens, removes one, or gets back in with a recovery code.
- **Deleting:** a deleted entity and its blobs are erased once every device knows.

There is a store for a folder and one in memory for the tests. Stores for iCloud, and secrets in the Keychain, are still to come.

## Build and test

On a Mac, run `swift test`. On Linux, install `zlib1g-dev`, `libsqlite3-dev` and Rust, run `tools/automerge-linux/setup.sh` once, then `swift test`.

`SYNCKIT_CHAOS=100 swift test --filter Chaos` runs 100 random histories, with devices that go offline, go back to a backup and stop at any moment.
