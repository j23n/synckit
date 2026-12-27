# The sync format

How SyncKit keeps one person's devices in step through storage that can't read anything. Every device has a full copy of the entities and works offline. The store holds only sealed objects. Edits merge with [Automerge](https://automerge.org).

This is format 1, and it isn't final: it can still change without a migration until the first app ships with it. Nobody outside has reviewed it. Someone should before anyone but its author relies on it.

## What it protects

| Someone with | Can learn or do |
| --- | --- |
| The store: the iCloud account, or Apple | How many vaults, devices, edits and blobs there are, how big they are within a padding bucket, when they were written and by which device ID, the devices' public keys, which app they're for, which device removed which and up to which log, and when the recovery code changed. They can delete objects or hold new ones back, which stops sync or delays it. When the vault is recovered and no device is left that remembers more, they can pass off an older state as the newest. They can put objects there that nobody can read. They can't read anything, and devices refuse anything they change, add, move or replay, except that they can wrap a keyring version again, which changes nothing it says. |
| A recording of the store and a future quantum computer | The same. The key exchange and the signatures are post-quantum, and the ciphers use 256-bit keys. |
| The store and the recovery code | Everything |
| The disk of a device in the vault, or a copy of the app's folder, without its Keychain | How many files there are, how big, and when they changed. The names of files hold device IDs. |
| An unlocked device in the vault | Everything on it, and everything written while it stays in the vault. It can add and remove devices, delete entities, claim to have read or saved what it hasn't, so that others skip it, make the others wait, such as by naming versions that nobody has, and make them take new IDs, each time with a new keyring version. It can put another device's ID in its changes. Devices it added stay when only it is removed. It can fill the keyring with devices until no other can be added by pairing, but not so that nothing can be removed or recovered ("Checking a version"). It can change the names of the others in the keyring; a device goes by the first name it saw. It can't change the recovery code, so the person can always take the vault back with it. |
| A device that was removed | What it already had, and while it still reaches the store, the objects that went up before the removal, blobs included. Once every device has seen the removal, it can't read anything new, and nothing it writes counts. It can't come back by itself either, whatever versions it writes. It can remove the others in a version that it writes next to its own removal, also under an ID that it had before. Then every device that saw its removal stays with it, and any other holds its edits back until its person removes the device or enters the recovery code. One that saw only the other version follows that one until it sees the removal, and what it writes until then can be read. From then on it holds its edits back ("Holding edits"). With a version that removes others, it can make each device ask the person whether those stay, after it was removed once for each of them. Until every device has seen the removal, a device that hasn't may pass its edits on. |
| The pairing code, seen while it's offered | Nothing, unless they can also write to the store. Then they can try to put their device in place of the person's, or the person's device in a vault of their own. Either way the two screens show different confirmation numbers, unless the attacker guesses right, one chance in a million. |

## Overview

```mermaid
flowchart LR
  subgraph Device
    E[Entities, one Automerge document each] --> O[Outbox]
    F[Files of blobs]
  end
  O -->|sealed and signed| L[This device's log]
  F -->|sealed in chunks| B[Blobs]
  L --- S[(Store)]
  B --- S
  K[Keyring versions] --- S
  P[Snapshots] --- S
  M[Read markers] --- S
```

- Everything the person edits is a set of **entities**. Each entity is one Automerge document.
- Large files are **blobs**. A document refers to them, and they go up and down apart from everything else.
- Each device writes its edits to **its own log**, numbered from 1.
- A **snapshot** holds every entity, so a new device starts from it and old logs can be deleted.
- Each device's **read marker** says how far it has read every log and which keyring version it follows, so nothing is deleted before everyone has it.
- The **keyring** lists the devices and holds the vault key, sealed to each device. Each version is signed by a device of the version before.

## Data model

### Entities

An entity is one Automerge document. It is the unit that merges, that's deleted, and that can be erased.

- **IDs** are `<kind>:<name>`, at most 512 characters with the colon. The kind uses lowercase letters, digits and `-`. The name uses those and `_/.:`. The name is either a random lowercase UUID, for things the person creates, or a natural key, such as `month:2026-12`, so that two devices that create the same thing offline edit the same document.
- **Granularity is the app's choice.** A smaller entity merges better and can be erased on its own. A bigger one costs less per record.
- **The app's own files or tables are a projection.** The entities are the truth for everything that syncs. The app works its projection out from them.

### Inside a document

- **Fields** sit in the root map. Their names are part of the app's format: never rename one, and keep fields you don't know. Names that start with `blob.` belong to SyncKit ("Blobs").
- **Text that two devices may edit at once** is an Automerge `Text` object, changed with `updateText`. Everything else is replaced whole.
- **Keyed records inside one document** are a map from the record's key to the record, never a list, so that two devices adding the same record share one entry.
- **Counters** are values in a map, never in a list ("Histories").
- **Nested maps made on two devices at once don't merge.** One map wins whole. Avoid it with IDs from natural keys, by flattening keys (`contacts.name`), or with a genesis change.
- **Genesis changes** make the containers that every copy of a document needs. Every device builds the change byte for byte the same: the actor is the first 16 bytes of `SHA-256("j23n-sync/1/genesis/<kind>/<n>")`, the timestamp 0, no message, and the same operations in the same order. It never changes. A kind that needs different containers gets number `n + 1`. The app tests each genesis change's hash against a fixed value.
- **Actors** say which device made a change. An Automerge actor is 32 bytes: the 16 bytes of the device's ID, then 16 random ones. A device picks new random bytes every time the app starts, and after it reads everything again: an actor and a change number name a change in Automerge, so two different changes must never share them, and with the ID alone, a database that went back to a backup would make them share. A device has its keys, and with them its ID ("Keys"), before it's in a vault, and keeps both when it starts or first joins one. Changes keep their actor in snapshots, and the keyring's `details` have the names of removed devices too. Genesis changes have no device. An actor is a claim by whoever wrote the log, so it's for showing, not for trusting.

### Histories

A stolen device can sign changes that Automerge applies, but after which nobody can load, merge or edit the document any more. So a device takes changes or a document into an entity only when, afterwards,

- the document, saved and loaded again, has the same heads,
- no change in it waits for one that isn't there,
- each new change but an actor's first names that actor's last one before it among those it builds on, as Automerge does,
- no new change increments a counter in a list, because Automerge 0.7.2 can't load a list with something inserted after such a counter,
- no new change has more than 256 MB before compression,
- it fits (below), and
- the operations of each new change are numbered from one more than the highest number in the changes it builds on, or from 1. That is what Automerge does. A gap could use up the numbers, which have 32 bits.

Otherwise it refuses the log or the snapshot as a damaged one. An edit made on the device that breaks a rule fails, and nothing of it is saved.

**How much fits.** Automerge packs repeated values: 100 bytes can hold a billion operations, which would take all of the app's memory. So a device counts what a log or a part of a snapshot holds before it gives any of it to Automerge, and refuses the whole object when that's more than

- 2,000,000 entries,
- 256 MB before compression, where each key or mark name counts as often as it's used, or
- 4,096 heads in one document,

or when an actor is longer than 32 bytes. For a change, the entries are its operations, or if that's more, the operations that those replace, the changes it builds on, or the other actors it names, and at least one. For a saved document they are its operations, the operations that replaced them, its changes, what those build on, and its actors or heads, all added up. So the changes of a document never come to more entries than the document. They can come to more bytes, because each change names its keys itself. A device splits what it writes into logs and parts that others take. When what goes out for one entity is too much for a log, the others refuse that log, and the device writes a snapshot at once, which has what they miss.

A document must keep to the same limits once the changes are in it, and be under 200 MB as saved. Several devices can go over that together without doing anything wrong, and a refused log would stop everything after it. So a device that finds that leaves out these changes, applies the rest of the log or snapshot, tombstones included, and goes on. From then on it also leaves out changes to that entity that build on some it doesn't have. It reports the entity as too large until it's deleted. Devices may have left out different changes, so the person deletes it on each. What such a device added may be nowhere else. So a device that left something out of an entity never erases it, one where it's alive doesn't either when another has, and one that starts over or recovers the vault keeps its own document when the merged one would be too big. An edit fails when the document has more than half as much afterwards: 1,000,000 entries, 128 MB before compression, or 100 MB as saved.

**Histories that clash.** A stolen device can also make two different changes with the same actor and number, and give one to each of two devices. Automerge can't merge their documents then. A device that meets the other document goes on with the one that has the lowest change hash that isn't in both, compared as hex, so that all devices end up with the same. It then copies into it, as a change of its own under a new actor, what the other one has under keys that this one lacks, also inside maps that both have, up to 64 levels deep. Where both have something else under a key, the value in the chosen document stays. It leaves out what it can't read there. It copies nothing when the tombstones hold all heads of the other one, or when the result would break a rule or come to 200 MB. All of the document goes out again in this device's next log, from its first change, also when the device had the chosen one already. It does this once for each document that it can't merge, by the entity and the heads, and then ignores that one: a snapshot that can never be read to the end brings it again in every sync. The same happens with a log whose changes are such a whole history. A log with only a part of one can't be applied, and a snapshot answers it ("Stuck devices").

### Deleting

A deleted entity gets a **tombstone**, `{heads, at, device, isKept?}`, where `heads` are the document's heads that the person saw when they deleted it.

- The entity is dead while its tombstones together hold every one of the document's current heads.
- An edit made on another device without knowing about the deletion adds a head that no tombstone holds, so the entity comes back. The sync report lists it as revived. It can be deleted again.
- When the person wants to keep an entity that came back, the device sets `isKept` on all its tombstones and sends them again. Two tombstones that differ only in that are the same one, and `isKept` wins. The devices no longer ask about an entity whose tombstones are all kept. `isKept` changes nothing about whether the entity is dead, and a later deletion adds a tombstone without it. A version of SyncKit that doesn't know it ignores it and goes on asking.
- A tombstone has at most 256 heads, and its `device` is a device ID. A log or snapshot part with any other counts as damaged. A device that deletes a document with more heads writes several, which together hold them all.
- An entity keeps at most 32 tombstones: first those that hold a head of the document that no newer one holds, then the newest by `at`.
- An entity with a random name is never edited while it's dead. Bringing it back makes a copy under a new ID, because another device may have erased the original. An entity with a natural key can be made again under the same ID; its document goes on. When it's made again with just what it held, the device still adds a change, because only a new head brings it back.

### Erasing

Only entities with a random name are erased. Another device could make one with a natural key again at any time, so its document stays, with its tombstones.

A device erases a dead entity once the deletion is **settled**: every other current device's read marker

- names the keyring version that this device follows,
- says it had read every log that this device had read when it first saw the entity dead, and
- says nothing about that device's own log, or about the logs of a removed one up to its `lastLog`, that this device hasn't read yet.

Then every edit made without knowing about the deletion has arrived, from devices that were in the vault then. A device counts what it had read once its own logs went out, so the deletion itself is in one of them. While it has applied only some parts of a snapshot, it counts and settles nothing, and writes no snapshot: a part may hold a deletion whose log it hasn't read.

Erasing removes the document, its tombstones and everything kept about it but its name. **The names of erased entities are kept for good**, 16 bytes each: the start of the SHA-256 of the whole ID, so that entities of two kinds may share a UUID. A device that joins another vault forgets them. One that sets up a new vault keeps them, because the vault begins with what that device has, and a device that joins later may still have the entity. Each snapshot's index lists those its writer knows, and every device reads each new index, so all of them learn a name even when only one device erased the entity itself. An older snapshot, or one that covers a removed device's logs, may still hold the entity as a living one. A device ignores anything about a name that's erased.

The next snapshot leaves erased entities out, and older snapshots and logs are deleted once it covers them.

A live document keeps the history of every value it ever held. Something that must be erasable on its own is its own entity.

### Blobs

A document refers to a blob in a root field `blob.<name>`, such as `blob.original`. The value is a string, `<writer>/<random>/<size>/<hash>`:

- `writer` is the device ID it was added under, `random` a lowercase UUID, and `size` the content's length in bytes, in decimal.
- The content is cut into chunks of 4 MiB − 4 bytes, the last one shorter. An empty blob has one empty chunk. `hash` is the SHA-256 of the chunks' SHA-256 hashes, joined, in hex.

Chunk `k`, from 1, is the object `blob/<writer>/<id>/<k>`. `id` is the first 16 bytes of the SHA-256 of the reference's text, in hex. So a made-up reference with the `random` of someone's blob, but another size or hash, names other objects, and whatever becomes of it leaves theirs alone. A blob of more than one chunk also has `/0`, the chunks' hashes joined, which goes up before the chunks or together with the first ones, so a reader can check each chunk as it arrives.

- Blob objects are sealed like all others but not signed. The reference is in a signed document, and its hash vouches for the content.
- A blob never changes. Changing a file adds a new one.
- Copying a reference's text to another entity refers to the same blob.
- When two devices set the same field at once, both values count as references until someone sets the field again.
- `size` is at most 2^40.
- A blob begins to go up once the log with the edit that refers to it is in the store. Otherwise a device that goes back to a backup without that edit would leave a blob that nobody knows of.
- A device checks a chunk against its hash before it sends it. A blob whose content is damaged or gone stays unsent, and the app hears of it, unless the store has all of it.
- When a chunk's name is taken, the device reads the object and replaces it if it isn't the chunk. It doesn't read chunks that were there before the upload began: it notes that nobody has checked them.
- A device may drop its copy of a blob, unless the keyring is disputed or it holds edits back, once all of it has gone up, the store has all of it safe ("The store"), and another device, if there is one, has read what refers to it. It first makes sure that the store lists all of them, and reads the chunks that nobody has checked. When some are missing or damaged, it sends them again instead. The store then may hold the only copy.
- **Repair.** A device that couldn't fetch a blob for a day, because the store lost or damaged some of it or it has no key for it, lists it in `missingBlobs` in its read marker, up to 256 of them, and others each day when there are more. A device with the file reads every chunk back, deletes those that are damaged or sealed under a vault key that the version it follows doesn't pass on, and uploads what's missing. It does so once for each marker.
- Once a week, and when the store has lost keyring versions, a device lists the blobs in the store. If some that it has a file of are missing, and still are a day later, it uploads them again. Otherwise nobody might notice until the last device with the file is gone, such as after the person deleted the app's data in iCloud.
- A device that was left out or removed and comes back sends its blobs again, because the others may have taken them for leftovers.

**Collecting.** When nothing on a device refers to a blob any more, the device notes it as dropped, with how far it had read. Once that is settled in the sense of "Erasing", it deletes the blob's objects: all that the store lists, and for a blob of up to 64 chunks also those that it doesn't, because it may list one late. In one sync it asks for no more than 64 that aren't listed, or for those of one blob, and leaves the other blobs for the next. It leaves out one that something refers to again by then. Its own files go in the same sync, also of the blobs that it leaves for the next. Snapshots list dropped blobs, so that a device that starts from one deletes them too if the others stop.

**Referring to a dropped blob again**, as an undo does, works while some device still has the blob's file. Another device may delete the objects before it knows. So each device that had noted the blob as dropped watches it until every device has read the new reference, settled as above. When it has the file and objects are missing, it uploads the blob again. Until then it doesn't drop its own copy. Without a vault, dropped blobs go when the app starts again. Once the deletion was settled, the files are gone too, and the reference leads nowhere.

### What doesn't sync

Anything the app can fetch or work out again, such as prices, caches or search indexes.

## On the device

A device keeps its copy in one folder, which no other device reads. So this can change without a new format version, but not without a migration.

- The **local key** is 32 random bytes in the app's `SecretStore`, made before the first file. Both keys below come from it with HKDF-SHA256, without a salt.
- The **database** has everything but the content of blobs. SQLCipher encrypts it, with the raw key for info `"j23n-sync/1/local/database"`. That includes its write-ahead log.
- **Blobs** are files in `blobs/`, named `<writer>-<id>`, with `.part` while they come down. A file is the blob's chunks one after another. Each is sealed with AES-256-GCM under the key for info `"j23n-sync/1/local/blob/<writer>-<random>"`, authenticating its number in decimal, and stored as nonce, ciphertext and tag. So each part of a video can be read on its own, and a file that was changed, cut short or swapped is noticed.
- The **CloudKit store** keeps the list of the objects' names in `cloud-listing`, sealed with AES-256-GCM under a random key of its own in the `SecretStore`, `cloud-listing-key`, and authenticated with `"j23n-sync/1/local/cloud-listing"`. Without it, all names are fetched again.
- The store of a **storage service** keeps the same in `service-listing`, with the key `service-listing-key` and `"j23n-sync/1/local/service-listing"`. What the person signed in with, such as Google's refresh token or Nextcloud's app password, is only in the `SecretStore`, under `service-<uuid>`.
- The app sees decrypted content in memory, or in a file that it exports itself.

Without the local key the folder can't be read. A device that finds one it can't open changes nothing and says so. That happens when the folder comes to another device, by a backup or Migration Assistant, because the key never leaves its own. The person then deletes the folder and joins again. Edits that hadn't gone out are lost with it.

## Keys

No cryptography is written here. Everything comes from CryptoKit, or [swift-crypto](https://github.com/apple/swift-crypto) on Linux. How the pieces fit together is ours, and is what a reviewer should look at.

| Key | What it is | Where it lives |
| --- | --- | --- |
| Vault key | 32 random bytes. A new one replaces it whenever a keyring version removes a device, changes the recovery code, is signed by the recovery key, or makes a change again after a fork. Its key ID is the first 8 bytes of `HKDF-SHA256(vault key, salt: vault ID, info: "j23n-sync/1/key-id")`. | In the keyring, sealed to each device and to the recovery key. Earlier vault keys are sealed under the current one. |
| Object key | 32 random bytes per object, for AES-256-GCM. Wrapped with AES-KW (RFC 3394) under `HKDF-SHA256(vault key, salt: vault ID, info: "j23n-sync/1/wrap")`. | In the object's header |
| Device keys | X-Wing (ML-KEM-768 with X25519) for receiving the vault key with HPKE, and ML-DSA-65 and P-256 for signing. A signature counts only if both verify. | Signing keys in the Secure Enclave where there is one. The device's ID is the first 16 bytes of `SHA-256("j23n-sync/1/device-id\0" + X-Wing key + ML-DSA key + P-256 key)`, over the public keys as in "Encodings", written as a lowercase UUID. So nobody can put keys of their own under another device's ID. The X-Wing seed and any software signing key in the app's `SecretStore`: the Keychain, `AfterFirstUnlockThisDeviceOnly`, not synchronized. |
| Local key | 32 random bytes ("On the device"). | In the same `SecretStore` |
| Recovery key | The same three kinds of key, derived from the recovery code: `HKDF-SHA256(code, salt: app ID, info: "j23n-sync/1/recovery/<part>")`, where the part is `x-wing`, `ml-dsa`, or `p256/<attempt>` with attempts from 0 until the bytes make a valid P-256 key. Each output is 32 bytes. | Nowhere. The person keeps the code. |
| Pairing key | `HKDF-SHA256(code, salt: app ID, info: "j23n-sync/1/pair/<purpose>")` | Nowhere. The code lives ten minutes. |

The **app ID** is the app's bundle ID, the keyring's `app`. HPKE uses the ciphersuite `XWingMLKEM768X25519_SHA256_AES_GCM_256`, with info `"j23n-sync/1/vault-key"` and the authenticated data `<vault ID>|<recipient>|<key ID in hex>`.

**Codes.** Both codes use the 32 characters `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`. Spaces and dashes are ignored and lowercase is accepted. A code goes into HKDF as its characters, uppercase, without spaces, in UTF-8.

- The **recovery code** is 30 random characters (150 bits) and 2 check characters, the first two bytes of `SHA-256("j23n-sync/1/recovery-check/" + the 30)`, each mod 32. All 32 characters go into HKDF. It's shown as eight groups of four.
- The **pairing code** is 18 random characters (90 bits) and 2 check characters, made like those of the recovery code with the label `j23n-sync/1/pair-check/`. All 20 go into HKDF. A device where the person types a code whose check characters don't fit asks them to compare it, and takes it when they say that it's the same: earlier versions made all 20 at random, and accept any 20. It's shown as five groups of four and as a QR code holding `j23n-pair:<app ID>:<the 20>`. When the vault is in a folder that the person picked, `:folder:<the folder's name>:<where it is>` follows, both percent-encoded and up to 60 characters, so that the new device can ask for the same one. When it's in an account with a storage service, `:service:<kind>:<account>` follows instead: `google-drive`, `onedrive` or `nextcloud`, and the account's name as the person knows it, such as an email address. Another word in place of `folder` or `service`, or another service, is another kind of place, and a device that doesn't know it refuses the code. The names and the place aren't secret and nothing is derived from them. It works once, for ten minutes.

## Sealed objects

Every object except `keys/` and `pair/` is sealed in the same way. Blobs skip steps 1 and 4.

1. **Encode** the value as a binary property list ("Encodings"). Compress it with zlib: 4 bytes of original size, big-endian, then a zlib stream (RFC 1950). A reader refuses more than 256 MB.
   Put it in an envelope `{keyring, body}`, with the ID of the keyring version that the device follows.
2. **Pad** it. The padded plaintext is its length (4 bytes, big-endian), the content, then zeros: up to 4 KiB in all, or above that up to the next multiple of 2^(⌊log2 n⌋ − 3) bytes, where n is the length before padding. That adds at most 12.5%.
3. **Encrypt** it with a new object key:

```
"JSY1"            4 bytes   magic and sealing format
key ID            8 bytes   which vault key wraps the object key
wrapped key      40 bytes   AES-KW of the object key
nonce            12 bytes ┐
ciphertext        n bytes ├ AES-256-GCM, authenticating the 52 header bytes + the object's name
tag              16 bytes ┘
```

4. **Sign** the result. The two signatures follow it: 3,309 bytes of ML-DSA-65, then 64 of P-256. Both cover `"j23n-sync/1/object\0" + vault ID + "\0" + name + "\0" + the bytes of step 3`.

The device that signs is the one in the object's name. A reader checks both signatures before it does anything else, so what a device didn't write is refused without any key, and can't pass for something whose key hasn't arrived.

The authenticated and signed name is the one inside the vault, without the vault ID (`log/<device>/<n>/<random>`). The vault is bound by the HKDF salt, the HPKE data and the signatures. A value that was signed is carried as its bytes and never encoded again. Unknown fields in a decoded value are ignored.

The keyring's `details` are sealed with steps 2 and 3, and its `earlier` keys with step 3 alone. The keyring's own signature covers both.

## The keyring

The keyring says who is in the vault. It's stored in plain view, signed, because a new device must be able to check it before it has any key.

```
Signed  { payload: bytes, signatures, recoveryProof? }
          signatures over "j23n-sync/1/keyring\0" + payload
Payload { format, app, vault, version, parent, signer, createdAt,
          devices: [{id, keys, addedAt}],
          removed: [{id, keys, lastLog, tag?}],
          recovery: public keys, settles?: [version ID],
          keyID, vaultKeys: [{recipient, key}],
          earlier: [{keyID, key}],
          details: sealed {device ID: {name, kind}} }
```

- A version's **ID** is the SHA-256 of its payload bytes, and it's stored as `keys/<version>/<ID in hex>`. A device ignores an object whose payload doesn't hash to the ID in its name or has another version number, one over 16 MB (16,000,000 bytes), and one with a `tag` that isn't 8 bytes.
- Versions are never deleted, and every device keeps every valid one it has seen. **When the store loses one,** any device puts it back, once it has been missing for an hour. When the store shows none at all, it puts them back at once: nobody could join or recover the vault meanwhile, and a new device might set up a second one. Once a week each device also reads them all and replaces those that aren't what their name says or whose signatures don't hold. A device that adds another puts back what's missing at once, because the new one checks every version since the first.
- `format` is the protocol version. `vault` is a lowercase UUID, made once. `parent` is the parent version's ID, empty in version 1. `signer` is a device ID, or `recovery`.
- `vaultKeys` holds the current vault key sealed to each device and to `recovery`. Every version has it sealed again for all of them, so an entry that a stolen device spoiled lasts only until the next version. The entry of a device whose key can't be sealed to is empty, so that a bad key stops no later change. `earlier` holds every older vault key the signer knows of, those of versions that lost included, except those it must withhold ("After losing"), sealed under the current one with the name `earlier/<key ID in hex>`. A reader skips one that doesn't open or isn't 32 bytes, and counts only those that open as passed on, whatever `keyID` says. A signer that knows more than 4,096 leaves out those that no version it knows has as its `keyID`.
- `details` holds the names of the devices, removed ones included, padded and sealed under the name `details/<version number>`. A signer cuts a name to 100 Unicode scalars and a kind to 20, and leaves out devices that the version neither lists nor removes. A device shows the first name it saw for an ID, because a stolen device could give itself another's.
- `lastLog` is the last log of a removed device that counts, and `tag` its tag ("Bodies"), where the device that wrote the version knows it.
- `settles` is only on a version that gives up other sides ("Forks").
- `recoveryProof` is a signature by the recovery key named in the payload, over `"j23n-sync/1/recovery-proof\0" + payload`. It's on version 1 and on every version that changes `recovery`, so a recovery code can tell the real vault from one the store made up.

### Checking a version

Version 1 has one device, which signed it, no removed ones, an empty parent and a valid `recoveryProof`.

A version C is a valid child of version P when:

1. `C.vault` and `C.app` are P's, `C.format` is P's or higher, `C.version` is `P.version + 1`, and `C.parent` is P's ID.
2. Its signer is a device in `P.devices` or `recovery`, and both signatures verify with that signer's keys in P.
3. No ID is in `C.devices` twice, in `C.removed` twice, or in both.
4. Everything in `P.removed` is in `C.removed`, unchanged. Every device of P is in `C.devices` or `C.removed`, with the same keys. Whatever else is in `C.removed` was in `P.devices`.
5. If C removes a device or changes `recovery`, its key ID isn't P's.
6. If C changes `recovery`, it is signed by `recovery` (P's), and its `recoveryProof` verifies with the new recovery key.
7. A device that C adds has keys of the right sizes: 1,216 bytes for X-Wing, 1,952 for ML-DSA-65 and 65 for P-256 (X9.63, uncompressed). So does `C.recovery`. The ID of such a device is the one that goes with its keys ("Keys"). The same holds for version 1.
8. If C removes its own signer, it removes nobody else and adds exactly one device: the signer under a **new ID**.
9. If C adds a device and is signed by one, `devices` and `removed` have at most 1,000 entries together, or 2,000 when C gives its signer a new ID. So whatever a stolen device writes, a version that removes it still fits. An addition that doesn't fit is dropped, and a device that needs a new ID waits.
10. `C.vaultKeys` names every device in `C.devices` and `recovery`, each once, and nobody else. The same holds for version 1.

A version that fails is ignored. A device can't tell that a key sealed to someone else is wrong. A device that finds its own wrong stops and says that the version is damaged, and recovery goes back to the newest version that the recovery key opens.

Numbers from other devices, such as `lastLog`, count only from 0 to 2^40, so that adding them up can't overflow. A list of them has fewer than 65,536.

### Forks

Two devices can change the keyring at once, so a version can have more than one valid child. Every device starts at version 1 and picks among the children of each version it comes to, until it reaches one without children.

The rule in one sentence: a removal voids what the removed device signed without knowing of it, and between devices that removed each other, another device or the recovery code decides.

**Which versions count.** A version R *voids* a version S when R removes the signer of S and doesn't descend from S. S can't descend from R, because a removed device can't sign after its removal. A device that takes a new ID ("Starting over") stays the same device. That doesn't void anything. When R removes a device, it also removes every ID that the device had before, on the way from version 1 to R. Otherwise the device could go on signing with its first keys. A recovery key is a signer too, and a version that replaces it removes it. Over all versions:

- Version 1 counts.
- A version is **void** when its parent is, or when a version that counts voids it.
- A version **counts** when its parent does, and every version that would void it is void itself.
- What this never settles is **open**. That happens only when removals go round in a circle, such as when two devices removed each other.

A device also takes for granted what it already followed: the versions from version 1 to the one it follows count, up to the first that is void for everyone. So a device that was removed can never void its own removal, whatever versions it writes and however many devices it adds.

**Which child to follow.** At each version, among its children:

1. *The recovery code goes first.* A child's side is the child and everything that descends from it. When the parent's recovery key signed a version on any side, only such sides are candidates. The one that replaced the key wins. When none did, the one with the most versions signed by it wins, then the one whose first version has the lowest ID. The other sides are overruled: from there on, nothing on them counts or voids anything. When several replaced the key, a device on one of them stays there, and any other stops. An old code that leaked must not move a device that follows a newer one, so nothing settles this by itself ("Two codes").
2. *Otherwise,* void children are out. Of the rest, the device takes the one that counts, and the one with the lowest ID if several do. To a device that already follows one that's open, that one counts too. When all are open, a device of the vault goes no further than the version they build on, and holds its edits back ("Holding edits"). What its person decides then settles it. A device from outside that recovers the vault stops with a **stalemate**. So two devices that remove each other stop nobody else.

A device for which some version on its way is open to everyone else reports the keyring as **disputed**. It goes on syncing, but deletes nothing from the store, because the other side may win. The recovery code settles both: a version that it signs on one side makes everyone go there.

**A device whose versions are void.** The followed version may list a device that a version which counts, but isn't followed, removed. That happens when a device made its change without seeing that removal, its version has the lower ID, and the person said that the removed device stays. Whatever that device signs is void for all the others, and still is after they said so. That goes for a new ID too, because the old one signs for it. So it makes none of its changes again, takes no new ID, passes on no keys for others, and also reports the keyring as disputed. Nor does it change a leaked vault key: it sends no edits until another device has, or the code settles it. After that it makes its changes again.

**A device that a side shut out.** Devices that removed each other may both be listed by the followed version, which counts because neither of them signed it. When one of them also removed a third device, nobody passes the key of its side on to that one ("After losing"). So the third device can't read what is written there, and reports the keyring as disputed too. Its own edits still go out. The recovery code settles this.

**Two codes.** Where the code itself was changed on several sides, every device reports the keyring as disputed until all devices of the version where they part have signed or acknowledged a version on its own side, from the one that changed the code there on. What a device followed on that side before doesn't count, because it may have left since. The person adds the devices they still have on the other sides to this one again. Then they give up the rest: a device writes a version whose `settles` holds the ID of a version on each other side. Every removal made during such a dispute has it too. It ends the dispute for a side when each device from before the fork either followed that side or isn't listed in that version.

**Acknowledgments.** A device that has read what it needs under a version writes `ack/<device>/<version ID>`, once. Nobody deletes one. It counts when a device that the version lists signed it. An acknowledgment may be sealed under a key its reader doesn't have yet; then it waits. Acknowledgments don't decide which version wins. They only tell a device when a change it made can't lose any more: once every device of its version, or of a later one on the way to the version followed, has acknowledged that one or one that descends from it.

**After losing.** Changes in versions that aren't followed must not get lost:

- *A device's own changes.* It keeps each change it made until that can't lose any more. A device whose keyring write failed can't know whether it arrived. It keeps the change for 30 days without making it again, and treats it like any other once the version shows up. If the version lost, the device makes the change again on top of the winner, with a new vault key. A change that makes no sense any more is dropped, and so is a removal that the recovery code overruled, and the addition of a device that any version removes. A removal also goes for the new ID that the device has taken since.
- *A removal where devices removed each other.* The device to remove may have signed the first version on the way to the followed one that is open to everyone else. On top of that version, a removal would be part of its side, and the sides would stay apart. So a device writes the removal next to it, on the version before it, if it was in the vault then. That voids the other version, and all devices come together again. Whom that version had removed is listed again, and the person is asked about them ("Holding edits"). Until then the removal passes no key on that this side has and the version before doesn't. When another device has added or removed one on this side since, or changed the code, or taken a new ID, all that would be undone too. Then the removal goes on top, and the recovery code settles the rest. The same holds when the device to remove signed only a later version.
- *What a use of the code overrules.* Whoever recovers the vault chooses who stays, so removals on the other sides are gone for good. A device still adds again what it added itself, and takes its own new ID again: whoever recovered the vault may not have seen that. Whoever only **changes the code** chooses nobody. Changes on the other sides that would count without it, up to the last recovery on the way to the followed version, are made again like any that lost. A change of the code ends no fight either: when it overrules a version that was open, whoever followed that one makes its removals again.
- *Removals.* When a version that lost was signed by a device that is still in the vault, any device that sees it makes its removals again, with the same `lastLog`, before it writes anything else: at once if it followed that version or the version counts, otherwise after a day. What an open version removed is made again only by a device that followed it, because each side speaks for itself. When its signer is out, only a device that followed it does so, and only if the version counts.
- *Additions.* After a day, any device makes an addition again that is in a version that lost and was signed by a device that is still in the vault, under that ID or one it took since, unless that version is open and this device didn't follow it. The device that made it may be lost itself. An addition isn't made again when any version removes the device, whoever signed it. The person adds it again.
- *Vault keys.* Devices keep the vault keys of losing versions that they can open, for reading. Every version they write passes them on in `earlier`. The exception is the key of a version that removed a device, or that descends from one that did: nobody passes it on while the followed version still lists that device or one that it added since, which could read with it what was written after its removal. The same goes for the key of a version that doesn't list a device that the followed one does and that any version removes. A removal that this device needn't listen to ("Holding edits") keeps no key from anyone. When the winner's devices lack one, the device that signed the losing version writes a version without a change that passes it on, and after a day any other that has the key does. While the keyring is disputed, nobody does that for another's version: two sides would answer each other's versions without end. For the same reason, a key of a version that is open to a device on no side stays withheld from the devices above also when the person says that they stay, and so does one from a side with another code: that side would see it with them, and change its key.
- *The vault key.* A device whose addition and removal both lost has the vault key of the version it was added to, and the followed version may use the same one without listing it. So any device that sees this writes a version with a new vault key before it sends anything else. It looks for a version that isn't followed, that has the followed one's key as `keyID` or in `earlier`, and that lists a device which the followed one doesn't and which any version removes. What a removed device says that the followed version doesn't list doesn't count here, because it could go on for ever, nor what a device says that such a one added.

A change of the recovery code isn't made again, because no device keeps the code.

**Holding edits.** The followed version may list a device that a version elsewhere removed, whether that one counts, is void, is open or was overruled by a change of the code. Nobody but the person can tell whether that device is stolen. So a device that sees both sends nothing that the other could read: no logs, snapshots, blobs or vault keys. It goes on when the person removes that device, says on this device that it stays, or recovers the vault with the code. Others' edits still come in.

- That a device stays answers the removals that this device has seen by then. Another removal asks again, because the device may have been stolen since. Only when the device behind a removal is out already does the answer also cover whatever it signs later. That device is the version's signer, or the one that added it on the way there from the followed versions, and it counts as one under all the IDs it had. So a removed device can ask only once about each. A recovery key that was replaced on the way to the followed version counts as a device that is out: whoever has the old code may have found it.
- What was removed before the last recovery on the way to the followed version, on a side that parted before it, doesn't matter any more. Whoever recovered the vault has chosen who stays.
- A version whose signer is out, and that removed this device too, doesn't matter either: a removed device could otherwise make everyone distrust everyone.
- The same goes for the devices that such a device added since, on the way to the followed version, and those that these added. One of them may be the same device under a new ID. Nobody but itself makes an addition again that it made in a version that lost.
- What a device writes itself during a sync may change who is listed, so it works this out again before it sends anything.
- The decision to hold is saved before the version is followed and before anything can fail, so nothing slips out in between.
- That a device stays is said on each device. Shared, a stolen device could say it for everyone.
- While a device holds edits that it hasn't sent, its read marker repeats what the last one said about what it has read, and the keyring version it named. Otherwise the others would erase or collect what those edits still refer to.
- It doesn't start over before that either, because the snapshot would give the edits away.

**Left out.** A device that the followed version neither lists nor removes was added by a version that lost. It stops writing to the store and waits until the device that added it does so again. If that device was itself removed or lost, the person adds it again. What it wrote counts once it's in; another device that already read some of it passes that on as its own edits.

**Removed, and back.** A device that the followed version removes stops, but goes on reading the keyring. If its removal turns out void, because the store showed the removal of its remover only later, it goes on where it was.

Nothing here is ever final. Two devices that see different versions could otherwise each finish on a side of their own, for good. Counting which side more devices follow doesn't decide either: a device can add others and acknowledge for them.

### Two vaults

If two devices set up a vault at the same time, there are two. For a day after setting one up, a device looks for another on each sync and reports it. The app asks the person whether another of their devices is setting up sync. If they say yes, the vault whose version 1 has the higher ID gives way: its device joins the other vault by pairing and takes its entities along. The app tells the person that this vault's recovery code is void. A device never switches vaults by itself, so the store can't move it by making up a vault.

A person who lost the recovery code can set up a new vault from a device in the old one. That device removes the other devices from the old vault first, so that each of them asks the person to add it again, and leaves the old vault. It doesn't report a vault that it left. What's in the old vault stays in the store, and the old recovery code still opens it.

## Objects in the store

| Name | Holds | Counts only when signed by |
| --- | --- | --- |
| `keys/<version>/<ID>` | A keyring version | See "Checking a version" |
| `ack/<device>/<version ID>` | That the device follows that keyring version | That device, listed in that version |
| `log/<device>/<n>/<random>` | Edits made on one device, numbered from 1 with no gaps | That device, while it's current |
| `snap/<device>/<random>/<k>` | Part `k`, from 1, of every entity at one point | That device, while it's current |
| `snap/<device>/<random>/index` | What the snapshot covers | The same |
| `seen/<device>/<n>` | How far that device has read | That device, while it's current |
| `blob/<writer>/<id>/<k>` | A chunk of a blob, or the hashes of its chunks | Nobody: a document's reference has its hash |
| `pair/<place>/<commit, offer, request, reply or refusal>` | The messages that add a device | Nobody: they're protected with the pairing code |

- In the store, the vault's ID follows the first part of the name: `keys/1/…` is stored as `keys/<vault ID>/1/…`. So listing `keys/` finds every vault without listing everything. Pairing messages are outside any vault.
- An object is never changed, only created or deleted.
- Names use lowercase letters, digits, `-` and `/`. A name that doesn't fit is ignored, iCloud Drive's conflict copies among them. `<random>` is a lowercase UUID. Numbers are written without leading zeros.
- A log's `<random>` is chosen when the log is made, so sending it again uses the same name. Two logs with the same device and number, both signed by it, mean that device's database went back. Readers stop there until the keyring removes the old ID. So do those who read another log under a number than the one that the next log names ("Bodies").
- An object that names a keyring version whose `format` the device doesn't know isn't read, also when that version lost. Its writer's log stops there for this device, which asks the person to update the app.
- An object that opens but fails its check isn't applied, and the sync report lists it. A log that can't be applied stops that device's log there.
- Anyone who can write to the store can put something under any name. What a device didn't sign says nothing about it: readers go by the log with that number that it did sign, and by the newest read marker that it signed. A device that finds such junk under a name it's about to write deletes it, or takes the next number ("Syncing", step 6).
- A signed object that names a keyring version the device hasn't seen, or a key it doesn't have, means the store hasn't shown everything. The device then writes nothing until it does.

### Bodies

```
Log           { after: {device: n}, previous?: tag, operations: [{entity, changes?, heads?, tombstones?}] }
SnapshotPart  { entities: [{entity, document, tombstones?}] }
SnapshotIndex { covers: {device: n}, tags: {device: tag}, at, parts, dropped: [blob reference], erased: 16 bytes each }
Seen          { applied: {device: n}, tags: {device: tag}, missing?: {device: n}, missingBlobs?: [blob reference], keyring, at, formats: [n] }
Ack           { version, id }
```

- `after` is how far the writer had read every other device's log when it wrote this one. A reader applies log `n` of a device after its log `n − 1`, and after it has read every other current device's log as far as `after` says, and a removed one's up to `lastLog`.
- `changes` are the bytes of Automerge's `encodeChangesSince`, and `heads` the document's heads with them. A reader that doesn't have those heads afterwards misses something the changes build on. It doesn't apply that log and tries the snapshots. That may be a log that doesn't count, such as one of a removed device past its `lastLog`. Then the reader waits: the writer sends everything again, and a snapshot, once it sees the same keyring ("Surplus"). A reader never says that it has read a log that it couldn't apply whole, or a snapshot, also when an entity's ID isn't one it can read. The one exception is a log of a device that it's about to remove: it leaves out what builds on logs that don't count, so that the rest of that log isn't lost.
- A snapshot's parts are about 4 MB each, before compression. They go up before the index and are deleted before it, so a snapshot whose index is there and whose parts aren't is on its way out. There are at most 2^20. `erased` holds the erased names ("Erasing"), joined.
- `covers` is how far the snapshot's writer had read every log, its own included. A device that applies it treats those logs as read, except those of devices that no keyring version it has seen lists: a stolen device could make up as many as it likes, and everyone would pass them on for good.
- The **tag** of a log is the first 8 bytes of the `<random>` in its name. It tells two logs with one number apart. `tags` has it for the last log of each device in `covers` or `applied`, where the writer knows it. So a device notices when another has read a log of its own that isn't the one it knows ("Starting over").
- `previous` is the tag of the writer's log before this one. A reader that read another log under that number doesn't read on, so that its marker goes on saying so. It also sends everything again, once for that device, because nobody else may have read that log. The same exceptions hold as for a log that can't be applied whole.
- A read marker's `applied` includes the writer's own latest log. A device writes a marker when something changed, and once a week. One that hasn't read what the vault has yet writes one only to say what it misses, with an empty `applied`. `missing` names, by device, the next log that the writer can't get past ("Stuck devices"), and `missingBlobs` the blobs it can't fetch ("Blobs").

## Syncing

A sync is one pass through these steps. Each step is saved in one transaction with what it did, so stopping anywhere loses nothing. Objects waiting to go up sit in an outbox as names and plain bodies. They're signed and sealed only when they're uploaded, with the keyring version the device follows then.

1. **Keyring.** Read new versions and acknowledgments, and follow the version that wins. If it removes this device, stop and say so, and look again on the next sync. Put back versions that the store lost. Make changes that lost again.
2. **Read markers and snapshot indexes** of the current devices.
3. **Went back?** If anything shows that this device's database went back, for example to a backup, start over ("Starting over").
4. **Logs.** Apply the other devices' logs in order. A device that has read nothing yet applies the snapshots first, and so does one that can't go on because a log is gone, or that lacks something a snapshot covers: the store may have lost the last log of a device, which leaves no gap. Snapshots that cover something new are applied newest first.
5. **Surplus.** If this device has read logs that don't count, those of a removed device past its `lastLog` or of a device whose addition lost, it sends every entity again as its own edits. So it does when the log it read under the number `lastLog` has another tag than the keyring says. Then it counts that device's logs only up to the one before, and reads the right one in a snapshot. The same goes for a part of a snapshot that it applied, when the rest won't come any more and the logs didn't bring it either. It also writes a snapshot, for those that can't read past one of its logs that builds on them.
6. **Stop here** if something is still missing: a keyring version, or, on a new device, what the device that added it had read. While the keyring is disputed, an object under a vault key that a known version names, but that this device doesn't have, isn't a reason to stop: it was written on another side, which gives this device no key. That object counts as one that can't be read. A device that still has to read everything again under a new ID stops before step 4. After a day, a new device, or one that takes a new ID, says in a read marker what it misses. When the store shows that it signed markers under that ID that it doesn't know, its database went back while it was reading. Then the marker comes after those, and the device starts over once it has read everything. It leaves a number out when the store has something under it.
7. **Write** an acknowledgment, the edits in logs of about 1 MB, unless it holds them, and a read marker if anything changed. Upload the outbox. When an object already exists, read it back: if this device signed it and it has the same body, it was sent before. If this device signed something else, also under a key it doesn't know, its database went back. Anything else is junk, which it replaces.
8. **Clean up:** erase, collect blobs, write a snapshot if one is due, delete what nobody needs.

Blobs go up and down in calls of their own, so a long video never holds up an edit.

**A snapshot is due** when there is none, when it's the only way to pass on a removed device's logs, when the first log after the newest one is gone, or another has been for a day, when another device asks for a log, after 64 logs that it doesn't cover (64 for each of its parts, up to 16), after 30 days if anything isn't covered, for the surplus above, and a day after the last one if this device knows an erased name that no snapshot lists. Its writer reads it back, and waits until all of it is safe in the store, before it deletes the ones it covers or counts on it for anything else. It keeps one that lists an erased name that its own doesn't. When it can't read its own back for a day, or another snapshot covers the same, it gives it up. A device that compares `covers` leaves out the logs that don't count: those of a removed device past its `lastLog`, or of a device whose addition lost. When the writer of a snapshot read past `lastLog`, or another log under that number, as the tags say, it may lack the right one, so the snapshot counts only up to the one before. Otherwise a snapshot from before a removal would seem to hold something the later ones lack, and stay for good with everything erased since. The newest snapshot is the one whose `covers` adds up to the most, then the one with the lowest name.

**What's deleted,** except while the keyring is disputed:

- A current device's log once the newest snapshot covers it and every current device has read it. A log stays that has the number of the last one read and another tag: it may be the only copy.
- A removed device's logs up to `lastLog` once the newest snapshot covers them. Those that don't count stay for 30 days after this device began to follow its keyring version, because the device may have taken a new ID and still be looking for them ("Starting over"). The same goes for blobs that only they refer to.
- A device's own older read markers, and those of removed devices.
- Snapshots of removed devices, once the newest covers their logs.

A device's own snapshot that isn't safe in the store yet doesn't count as the newest.

**Stuck devices.** A device that hasn't got past another's log for a day, because it's damaged or gone, or lacks one that a snapshot covers, says so in `missing` in its read marker. A device that has read that log writes a snapshot, unless it has found one that covers it since it found the marker, by its own clock: the log's writer at once, and the others a day later. The same goes for the logs of a removed device up to `lastLog`, which only snapshots have. One from before the marker may be damaged itself. Once a week, the writer of the newest snapshot also reads it back, and writes another if it's damaged. While the logs of one device can't be read, those of the others go on, unless they build on them. An object that the store lists but can't hand over counts as not shown yet. Only a keyring version that can't be read stops a sync.

**Quiet devices.** A device that hasn't written a read marker for 14 days is reported. It holds up erasing, collecting and deleting logs. After 90 days the app offers to remove it.

**What the app hears.** An entity that another device changed or deleted is in every sync report until the app says that it has handled it. So nothing is missed when a sync fails halfway or the app stops.

The store's listing may be incomplete for a while. A step that finds less than it expects tries again on the next sync.

### Starting over

A device's database went back when the store shows a log, read marker or snapshot of its own that it doesn't know, two logs that it signed share a number, another device's log or marker names a log of its own that it doesn't know, or the `tags` of a marker or snapshot differ from what it or another one says about the same log of its own, or the store holds something else that it signed under a name it's about to write. Only what it signed counts.

1. It makes a new device ID and keys. It reads everything into a new copy, its own old logs up to `lastLog` included, and waits until the store shows at least what it had read before. `lastLog` is the last of its logs that everyone can read: those a snapshot covers and the ones after, up to a number that's missing or was used twice. When `tags` differ, devices have read different logs under one number, and the version it writes has 0 as `lastLog`: then each of them sends what it had read from this device again ("Surplus"), and this device sends all it has. It writes a snapshot of that copy, signed by the new ID and sealed under the keyring version it follows, which the others ignore for now. Once all of it is safe in the store, it writes a keyring version, signed with its old keys, that removes the old ID and adds the new one. In this order, the snapshots and logs of the old ID, which stop counting, are never the only ones. If the store lacks a part of the snapshot a day later, the device writes another. What the store should have, but hasn't shown for a week, it goes on without: this device has it, and sends it in step 3.
2. It reads everything again under the new ID.
3. It merges in every entity it had, deleted ones too, and sends what the vault lacks as its own. So it has read what it had read before, and its `applied` says so, also where the store has lost those logs: a new device may be waiting for them. What it has erased stays erased, also when the store has lost the log that deleted it.
4. For 60 days, on each sync, it looks for logs of its old ID that don't count, reads the edits it no longer has from them, and sends those as its own. The store may show them late.

When the folder goes back to before the device took a new ID, the version followed removes the old ID, and the old ID signed that version itself. A device that still has the keys of the ID it added goes on with step 2. If the old ID's keys are gone already, because that version can't lose any more, it keeps its entities but isn't in the vault. When it joins the same vault again, it merges them in like a device that starts over.

### Turning sync off

A person can turn sync off on a device that is in the vault. The device then keeps its entities, forgets the keyring and what waited to go out, and writes nothing to the store. A device can't remove itself (rule 8 of "Checking a version"), so the others still list it, and wait for it as for any device that is quiet, until one of them removes it. Its keys stay in its Keychain, because only they may open some keyring versions.

It comes back like a device whose old ID's keys are gone: it joins under a new ID, or recovers the vault, and merges its entities in.

## Adding a device

The two devices talk through messages at `pair/<place>/`, each sealed with AES-256-GCM under its own pairing key (`commit`, `offer`, `request`, `reply`, `refusal`), authenticating its name, and stored as nonce, ciphertext and tag. A message is at most 1 MB. `place` is the first 16 bytes, in hex, of the pairing key `place`.

1. A device in the vault (the **offering device**) shows a pairing code.
2. The new device makes its keys and a random 32-byte nonce. Its device ID is the one its edits have had since before it was in any vault ("Actors"), or a new one if it ever offered that to a vault. It notes that in the `SecretStore` too, because its folder may go back to before. It builds its request but doesn't send it yet. It writes `commit`: the SHA-256 of the request's encoded bytes.
3. The offering device writes `offer`: the vault ID, the ID of the keyring version it follows, and its own random 32-byte nonce. It accepts no other commitment for this code.
4. The new device writes `request`. It accepts no other offer.
5. The offering device checks that the request hashes to `commit`, that the device ID goes with the keys, and that it isn't in `devices` or `removed`.
6. Both devices show a **confirmation number**: the first 4 bytes of `SHA-256("j23n-sync/1/pair/confirm\0" + offer bytes + request bytes)`, over the encoded bytes before sealing, as a big-endian number, mod 1,000,000, in six digits. The person compares them and confirms **on both devices**.
7. The offering device syncs. If the offered version lost meanwhile, the code is void. It writes a keyring version that adds the device, then `reply`: that version's number and ID, the new device's public keys, and how far it has read every log.
8. The new device checks that the reply names its own keys, that the version is in the offer's vault and descends from the offer's version, and every version back to version 1. It joins, and may edit entities once it has read as far as the reply says.

If the person doesn't add the device after the offering device has read `commit`, because the numbers differ or they changed their mind, the offering device writes `refusal`, an empty message, and deletes the others. The new device then stops. Until it reads `reply` or `refusal`, it waits until the code expires: a message that is missing means nothing, because the store may show it late.

Each side commits to what it sends before it sees what the other sends. Someone who has the code and can write to the store can't steer either number, so the two match by chance only, one time in a million. The confirmation on the new device keeps it out of an attacker's vault, and the one on the offering device keeps an attacker's device out of this one.

The code never goes through the store. With 90 bits, the store can't work it out from the place name within ten minutes, and someone who works it out later finds public keys and a device name.

## Removing a device

1. The removing device syncs first, to read what it can of what the other device wrote.
2. It makes sure that a snapshot by another device covers what the removed one wrote and what its snapshots cover, because neither counts afterwards. If there is none, it writes one.
3. It writes a keyring version that moves the device to `removed`, with `lastLog` set to the last of its logs that this device has read, and a new vault key.

When the device has taken a new ID meanwhile, that one is removed.

A device that is starting over can remove another at once, with 0 as `lastLog`. It reads what it can, also the other's snapshots when only they still have what this device wrote before it went back, and skips step 2, because the other may have spoiled what this one waits to read. This device sends all it has once it has started over, and everyone else who has read some of those logs sends what they said again ("Surplus").

The other devices get those edits from the snapshot, because they don't read a removed device's logs any more. This works while the removed device holds everyone up by naming a keyring version that nobody has. A device that holds its edits back ("Holding edits") skips step 2, which would give them away, and writes the snapshot after the removal.

## Recovery

When every device is lost, the recovery code opens the vault.

1. Derive the recovery keys from the code.
2. Find the newest version whose `recovery` matches those keys and whose `recoveryProof` verifies. The store can't make one up, and through `parent` it vouches for every version before it. Follow the versions as every device does. A device that is in the vault goes on from the version it follows, if the code counts there. Otherwise the code opens every version that a device may follow, that has these recovery keys, and that descends from the newest one the code proves. If there are none, the code doesn't open the vault. If there are several, because devices removed each other, the person picks one by its list of devices. A thief can make a side that looks like the person's, with a device of the same name, so only devices that every side lists can be kept; the others are added again. If the store has versions that can't be checked, stop: their parent is missing, or they are damaged, or their signatures are. A device that knows them puts them back when it syncs, and going on would lock out every device that they added. When the store can't be reached, stop too, and try later. The person can still pick a side. A newer `format` stops recovery, unless the person accepts losses. Then it goes on from the last version whose format it knows.
3. Open the vault key sealed to `recovery`, and with it the earlier keys. If it doesn't open, take the keys of the newest version where it does. The list of devices is still that of the last one.
4. Read everything. If read markers, the listed logs, or the `lastLog` of removed devices show more than could be read, or a device has neither a read marker nor a snapshot, stop, unless the person accepts losing them. When they do and no other device is kept, what can't be applied is left out and the rest is read.
5. Make a new device. Build the version, signed by `recovery` with a new vault key, that adds it and removes the others, except those the person keeps.
6. Write a snapshot signed by the new device, wait until all of it is safe in the store, and then write the version. In this order, stopping or losing this device in between leaves the vault as it was.
7. A device that was in the vault merges in every entity it had, like one that starts over. But it forgets which names it erased, and goes by the vault's snapshots: another side may have brought such an entity back. So does a device that joins the same vault again. So the device of the healthy side loses nothing when the code settles a dispute.

**Changing the code.** The person enters the current code on a device. The device writes a version signed by `recovery` with the new recovery keys, a `recoveryProof` by them, and a new vault key. The old code then opens only what was written before. Needing the current code means a stolen device can't lock the person out. A change of the code keeps every removal and addition that crosses it ("After losing").

**Losing the code.** A lost code can't be replaced in the same vault. A device sets up another vault from its own copy, and the others join it. Blobs that only the old vault has can't be fetched from the new one, so it fetches them first.

## Format versions

- The keyring's `format` is the version of this protocol the vault uses. A device that doesn't know it stops syncing and asks the person to update the app. A removed or stolen device can claim one too, so recovery can go back to before it.
- Each read marker lists in `formats` the versions its device can use. A future app raises `format` only when every current device's latest marker lists the new version. Format 1 has no step for it.
- The version that raises `format` still follows the old format's rules, so that every device can check it and notice. Whatever a later format changes, these keys of a keyring payload keep their names and meaning: `format`, `app`, `vault`, `version`, `parent`, `signer`, `createdAt`, `devices`, `removed`, `recovery`, `keyID`, `vaultKeys`, `earlier` and `details`.
- A change that a device of the current format couldn't read needs a new format version. So does a new field, unless losing it at any time does no harm: a device that doesn't know it drops it whenever it writes the value again, as in a snapshot or a later keyring version. The same goes for the characters of an entity's ID. The fields inside documents are the app's own, and every device keeps those it doesn't know.
- The magic `JSY1` names the sealing format.

## Encodings

Values are binary property lists, as Swift's `PropertyListEncoder` writes them with `outputFormat = .binary`. `?` marks a key that's left out when it has no value.

```
PublicKeys     { agreement: data, mldsa: data, p256: data }
Signatures     { mldsa: data, p256: data }
SealedKey      { encapsulated: data, ciphertext: data }
Device         { id: string, keys: PublicKeys, addedAt: date }
Removed        { id: string, keys: PublicKeys, lastLog: integer, tag?: data }
Details        { name: string, kind: string }                  kind: such as "mac", "iphone" or "ipad"
Signed         { payload: data, signatures: Signatures, recoveryProof?: Signatures }
Payload        { format: integer, app: string, vault: string, version: integer, parent: data,
                 signer: string, createdAt: date, devices: [Device], removed: [Removed], recovery: PublicKeys,
                 keyID: data, vaultKeys: [{recipient: string, key: SealedKey}],
                 earlier: [{keyID: data, key: data}], details: data, settles?: [data] }
Envelope       { keyring: data, body: data }
Log            { after: {string: integer}, previous?: data, operations: [Operation] }
Operation      { entity: string, changes?: data, heads?: data, tombstones?: [Tombstone] }
Tombstone      { heads: data, at: date, device: string, isKept?: bool }
SnapshotIndex  { covers: {string: integer}, tags: {string: data}, at: date, parts: integer,
                 dropped: [string], erased: data }
SnapshotPart   { entities: [{entity: string, document: data, tombstones?: [Tombstone]}] }
Seen           { applied: {string: integer}, tags: {string: data}, missing?: {string: integer}, missingBlobs?: [string],
                 keyring: data, at: date, formats: [integer] }
Ack            { version: integer, id: data }
PairCommit     { hash: data }
PairOffer      { vault: string, keyring: data, nonce: data }
PairRequest    { device: Device, details: Details, nonce: data }
PairReply      { version: integer, id: data, requester: PublicKeys, applied: {string: integer} }
```

- **Keys:** `agreement` is X-Wing's raw public key, `mldsa` ML-DSA-65's raw public key, and `p256` the uncompressed X9.63 point (65 bytes). Private keys made from a seed use the 32-byte seed form.
- **Signatures:** `mldsa` is pure ML-DSA-65 with an empty context. `p256` is ECDSA with SHA-256, as raw `r ‖ s` (64 bytes).
- **Strings** go into HKDF salts, HPKE data and signed messages as UTF-8. Hex is lowercase. The signer and recipient for the recovery key is the literal `recovery`.
- **Automerge:** `changes` and `document` are in Automerge's binary format, which is part of this one. A new version of Automerge that writes something the old one can't read needs a new format version. `heads` is the document's change hashes, sorted, 32 bytes each, joined. `document` is Automerge's `save()`.
- **Dates** are property list dates.
- **HPKE** is used in base mode: the keyring's signature, not HPKE, says who sealed a key.
- **A dictionary with a key twice** isn't valid, and readers may take either value. Nothing depends on which, because a signature covers the bytes, and what a value means is worked out from the decoded value alone.

## The store

A store lists, reads, creates and deletes objects by name (`ObjectStore`). It may show objects late, in any order, and need not refuse to create a name that exists: keyring versions are named by their hash, logs and snapshots carry a random part, and pairing messages are checked by both sides. It must never show half an object.

It also says whether an object is **safe** (`isStored`): held by the service, and not only by this device. iCloud Drive shows a file at once and uploads it later. An object that the store doesn't have isn't safe. Until an object is safe, nothing that it replaces is deleted: not the logs and snapshots that a snapshot covers, nor a device's own copy of a blob.

A folder that another app keeps in step may not be able to tell. There an object counts as safe once it's written, or logs would never be tidied up and a recovery would never end. But it isn't **confirmed** (`isConfirmed`), and a device drops its own copy of a blob only once every object of it is.

| Store | Notes |
| --- | --- |
| A folder (`FolderObjectStore`) | Files are written beside their name, then hard-linked into place. For iCloud Drive the app passes a `FolderAccess` that coordinates access and downloads files first, for a folder outside `Documents/`: `CoordinatedFolderAccess` writes a file elsewhere on the volume, then moves it into place. For a folder that the person picks, `SyncPlaceStore` keeps the objects in a folder of the app's own inside it. |
| CloudKit, the private database (`CloudKitObjectStore`) | One record of type `SealedObject` per object, in a zone of its own. The record's name is the object's, with `.` in place of `/`. The object is in the field `data`, or in the asset `file` when it's over 200,000 bytes. A record that exists is never overwritten. |
| Google Drive (`ServiceObjectStore`) | One file per object in a folder that the app made, which it finds by the private property `synckit`, so the person may move or rename it. Devices that start at the same time may each make one, and then all count. Google gives the app only the files that it made (`drive.file`). |
| OneDrive (`ServiceObjectStore`) | One file per object in the app's own folder, which is all that it can reach (`Files.ReadWrite.AppFolder`). In it is the folder with the app's name for it, and there `main` and `blobs`. |
| Nextcloud (`ServiceObjectStore`) | One file per object over WebDAV, in a folder at the top of the person's files. `main` has everything but blobs. A blob is in one of 256 folders of `blobs`, named by the first byte of the SHA-256 of its name. An app password can't be limited to that folder, so the app has access to all of the person's files. |

A storage service is only sent to over HTTPS, and a redirect is never followed. A file there is named like its object, with `.` in place of `/`. Files with other names are ignored, and so is what the service adds to a name. One that exists is never overwritten.

When the person deletes the app's data in iCloud's settings, the CloudKit store uploads nothing until the app has asked whether they want to go on. The same holds when another iCloud account is signed in than the one its list of names is of, and for a storage service when the app's folder was deleted there or is in the trash.

Deleted objects may stay with the store for a while; iCloud Drive keeps some for up to 30 days. SyncKit deletes for good at Google Drive, and asks Nextcloud to skip its trash. OneDrive keeps them in the recycle bin. They're sealed, so this matters only if a vault key leaks later.

## Known limits

- **Two devices that remove each other** each go on with their own list of devices until the person removes one of them on a third device, or enters the recovery code on one they have. A third device sends nothing until then. When the third device removed one of them before it saw that the other had removed that one too, it's on a side as well, and only the code or adding the other side's devices again brings them together. The same goes when anyone else on its side has added or removed a device since, changed the code or taken a new ID. The devices of one side can't read what the other writes, and report those that they still list as ones they can't read to the end. A new device can't recover the vault without picking a side. Someone with a stolen device can force this. They can't win it. Until then, a device may lack what one on another side wrote and report that it waits or is behind, and one that is starting over may not finish.
- **Whoever removes first in time doesn't count.** There is no trusted clock, so a version written late next to an old one is judged like one written then.
- **A device removed at the same moment as it removes another** loses: if A removes B while C removes A, B stays. The person sees B in the list and removes it again.
- **A code changed twice at once** on devices that didn't see each other leaves two sides, each with its own code, until the person adds the devices of one side to the other again and gives up what's left.
- **A new device during a dispute** joins the side of the device that adds it.
- **The keyring grows.** Versions are never deleted, and each lists every device there ever was, with its keys: about 4.5 KB for each current device and 3.3 KB for each removed one. Thirty changes with ten devices come to about 2 MB.
- **A device in the vault is trusted.** It can delete entities, fill documents up to the size where nobody can add to them, claim that its snapshot covers logs it doesn't, so that others skip them, and stop sync by naming a key that nobody has. Removing it ends that. Whoever can only write to the store can delete everything in it, but nobody loses anything on their devices.
- **A removal by a device that was itself removed** doesn't count for devices that hadn't followed it. Everyone holds edits back until the person decides, on each device.
- **Removing a device doesn't wait** until the snapshot with its last edits is safe in the store, so that a stolen one is out at once. If the device that removed it breaks or is removed itself before that, edits that only it had read are missing. The others report the removed device as one they can't read to the end, and recovering stops until the person accepts the loss.
- **A keyring filled by a stolen device** takes no more devices by pairing once it has 1,000, removed ones included. The recovery code still adds them, one device at a time, and a new vault is the way out.
- **A claim of a newer `format`** by a stolen device stops the others until the person recovers the vault with the code and accepts losses.
- **A deletion can be lost with a backup.** If a device deleted an entity, went back to a backup from before it, and the store lost the log with the deletion, the entity is alive again.
- **An entity deleted from two histories.** An edit that hadn't gone out when the backup was made may come back for an entity that was since deleted and has a natural key. One with a random name stays erased.
- **An edit that builds on a removed device's last edits** can't be read by the others until the device that wrote it syncs again. If that one is removed or lost before, the edit is lost too.
- **A stopped recovery** leaves a snapshot nobody reads.
- **A device that's lost for good** and never removed holds up erasing. So does the old ID of a device that joined again as a new one. The person removes it from the list.
- **Different changes for different devices.** What a stolen device told one device and not another stays different on them, unnoticed, until someone edits that entity. If the histories clash then, one value stays where both have one under the same key, which may undo an edit made in between, and what one of them deleted may be back.
- **An entry spoiled before a dispute.** If a stolen device spoiled another's entry in `vaultKeys` while that one was off, and devices removed each other before it came back, it can't read on until the person enters the recovery code on it.
- **A `lastLog` that a stolen device made up** for its old ID can be a log that nobody has. Every device then reports that ID as one it can't read to the end, for good, and recovering needs the person to accept the loss.
- **A photo of an entity with a natural key** goes with it. Deleting such an entity deletes its `blob.*` fields too, so an edit made at the same time brings it back without them.
- **Undo** can't bring back a blob that was collected on every device that had its file.
- **Size.** Every device has every entity, and every snapshot holds all of them. An edit that makes a document 100 MB or bigger is refused. So is one that brings it over about a million operations, where each character typed into a text is one, and the history counts too. What several devices added at once may come to twice that together. Beyond it, each device leaves something out and says so ("Histories"). Such an entity takes up its space for good, also deleted, and one with a natural key can't be used again. Blobs go up a few chunks at a time.

## Differences from the first design

apple-ci's `docs/encrypted-sync.md` describes the design this one started from. These are the differences:

| First design | Here | Why |
| --- | --- | --- |
| A version is final once every device acknowledged it | No version is final; the choice always starts at version 1 | Two sides could each become final, on different devices |
| At a fork, the lowest ID wins unless a side removes the other's signer | A removal voids everything its device signs elsewhere, however deep; circles wait for another device or the recovery code, and what counts goes first | A device that was removed could write a late version next to the one that added its remover, and take the vault back |
| The signer is outside what's hashed | It's in the payload | One version could be signed again by someone else under the same ID |
| Versions are written again for good, with codes kept for it | The recovery code is never stored | A stolen device's Keychain held it |
| The Automerge actor is the device ID | The ID and random bytes, new at every start | A database that went back would make different changes with the same name |
| Signatures are inside the encryption | They follow it | Junk that names an unknown key looked like an object that came early, and stopped sync |
| A device that starts over notes values and writes them again | It merges its documents | Nothing is lost, and text merges |
| Snapshots are one object, and don't say what was erased | Parts, and an index with the names of erased entities | Size; and an older snapshot could bring an erased entity back |
| App streams for large data | Blobs | Any device can add one, and they are collected |
| The new device joins on its own | The person confirms on both devices | The new device could land in an attacker's vault |
| The vault's ID comes first in names | After the first part | Finding vaults without listing every object |
| A vault can be closed | It can't | A stolen device could close it |
