# The sync format

How SyncKit keeps one person's devices in step through storage that can't read anything. Every device has a full copy of the entities and works offline. The store holds only sealed objects. Edits merge with [Automerge](https://automerge.org).

This is format 1, and it isn't final: it can still change without a migration until the first app ships with it. Nobody outside has reviewed it. Someone should before anyone but its author relies on it.

## What it protects

| Someone with | Can learn or do |
| --- | --- |
| The store: the iCloud account, or Apple | How many vaults, devices, edits and blobs there are, how big they are within a padding bucket, when they were written and by which device ID, the devices' public keys, which app they're for, which device removed which and up to which log, and when the recovery code changed. They can delete objects or hold new ones back, which stops sync or delays it. When the vault is recovered and no device is left that remembers more, they can pass off an older state as the newest. They can't read anything, and devices refuse anything they change, add, move or replay. |
| A recording of the store and a future quantum computer | The same. The key exchange and the signatures are post-quantum, and the ciphers use 256-bit keys. |
| The store and the recovery code | Everything |
| The disk of a device in the vault, or a copy of the app's folder, without its Keychain | How many files there are, how big, and when they changed. The names of files hold device IDs. |
| An unlocked device in the vault | Everything on it, and everything written while it stays in the vault. It can add and remove devices, delete entities, and claim to have read or saved what it hasn't, so that others skip it. It can't change the recovery code, so the person can always take the vault back with it. |
| A device that was removed | What it already had, and while it still reaches the store, the objects that went up before the removal, blobs included. Once every device has seen the removal, it can't read anything new, and nothing it writes counts. It can't take the vault back either, whatever versions it writes. Until then, a device that hasn't seen the removal may pass its edits on. |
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

- **IDs** are `<kind>:<name>`, less than 512 characters. The kind uses lowercase letters, digits and `-`. The name uses those and `_/.:`. The name is either a random lowercase UUID, for things the person creates, or a natural key, such as `month:2026-12`, so that two devices that create the same thing offline edit the same document.
- **Granularity is the app's choice.** A smaller entity merges better and can be erased on its own. A bigger one costs less per record.
- **The app's own files or tables are a projection.** The entities are the truth for everything that syncs. The app works its projection out from them.

### Inside a document

- **Fields** sit in the root map. Their names are part of the app's format: never rename one, and keep fields you don't know. Names that start with `blob.` belong to SyncKit ("Blobs").
- **Text that two devices may edit at once** is an Automerge `Text` object, changed with `updateText`. Everything else is replaced whole.
- **Keyed records inside one document** are a map from the record's key to the record, never a list, so that two devices adding the same record share one entry.
- **Nested maps made on two devices at once don't merge.** One map wins whole. Avoid it with IDs from natural keys, by flattening keys (`contacts.name`), or with a genesis change.
- **Genesis changes** make the containers that every copy of a document needs. Every device builds the change byte for byte the same: the actor is the first 16 bytes of `SHA-256("j23n-sync/1/genesis/<kind>/<n>")`, the timestamp 0, no message, and the same operations in the same order. It never changes. A kind that needs different containers gets number `n + 1`. The app tests each genesis change's hash against a fixed value.
- **Actors.** A device picks a new random Automerge actor every time the app starts, and after it reads everything again. An actor and a change number name a change in Automerge, so two different changes must never share them. With a device's ID as the actor, a database that went back to a backup would make them share.

### Deleting

A deleted entity gets a **tombstone**, `{heads, at, device}`, where `heads` are the document's heads that the person saw when they deleted it.

- The entity is dead while its tombstones together hold every one of the document's current heads.
- An edit made on another device without knowing about the deletion adds a head that no tombstone holds, so the entity comes back. The sync report lists it as revived. It can be deleted again.
- An entity with a random name is never edited while it's dead. Bringing it back makes a copy under a new ID, because another device may have erased the original. An entity with a natural key can be made again under the same ID; its document goes on.

### Erasing

Only entities with a random name are erased. Another device could make one with a natural key again at any time, so its document stays, with its tombstones.

A device erases a dead entity once the deletion is **settled**: every other current device's read marker

- names the keyring version that this device follows,
- says it had read every log that this device had read when it first saw the entity dead, and
- says nothing about that device's own log that this device hasn't read yet.

Then every edit made without knowing about the deletion has arrived, from devices that were in the vault then. A device counts what it had read once its own logs went out, so the deletion itself is in one of them.

Erasing removes the document, its tombstones and everything kept about it but its name. **The names of erased entities are kept for good**, 16 bytes each. Each snapshot's index lists those its writer knows, and every device reads each new index, so all of them learn a name even when only one device erased the entity itself. An older snapshot, or one that covers a removed device's logs, may still hold the entity as a living one. A device ignores anything about a name that's erased.

The next snapshot leaves erased entities out, and older snapshots and logs are deleted once it covers them.

A live document keeps the history of every value it ever held. Something that must be erasable on its own is its own entity.

### Blobs

A document refers to a blob in a root field `blob.<name>`, such as `blob.original`. The value is a string, `<writer>/<random>/<size>/<hash>`:

- `writer` is the device ID it was added under, `random` a lowercase UUID, and `size` the content's length in bytes, in decimal.
- The content is cut into chunks of 4 MiB − 4 bytes, the last one shorter. An empty blob has one empty chunk. `hash` is the SHA-256 of the chunks' SHA-256 hashes, joined, in hex.

Chunk `k`, from 1, is the object `blob/<writer>/<random>/<k>`. A blob of more than one chunk also has `/0`, the chunks' hashes joined, which goes up first, so a reader can check each chunk as it arrives.

- Blob objects are sealed like all others but not signed. The reference is in a signed document, and its hash vouches for the content.
- A blob never changes. Changing a file adds a new one.
- Copying a reference's text to another entity refers to the same blob.
- When two devices set the same field at once, both values count as references until someone sets the field again.
- A device checks a chunk against its hash before it sends it. A blob whose content is damaged or gone stays unsent, and the app hears of it.
- A device may drop its copy of a blob once all of it has gone up and another device, if there is one, has read what refers to it. The store then may hold the only copy.
- A device that was left out or removed and comes back sends its blobs again, because the others may have taken them for leftovers.

**Collecting.** When nothing on a device refers to a blob any more, the device notes it as dropped, with how far it had read. Once that is settled in the sense of "Erasing", it deletes the blob's objects. Snapshots list dropped blobs, so that a device that starts from one deletes them too if the others stop.

**Referring to a dropped blob again**, as an undo does, works while some device still has the blob's file. Another device may delete the objects before it knows. So each device that had noted the blob as dropped watches it until every device has read the new reference, settled as above. When it has the file and objects are missing, it uploads the blob again. Until then it doesn't drop its own copy. Once the deletion was settled, the files are gone too, and the reference leads nowhere.

### What doesn't sync

Anything the app can fetch or work out again, such as prices, caches or search indexes.

## On the device

A device keeps its copy in one folder, which no other device reads. So this can change without a new format version, but not without a migration.

- The **local key** is 32 random bytes in the app's `SecretStore`, made before the first file. Both keys below come from it with HKDF-SHA256, without a salt.
- The **database** has everything but the content of blobs. SQLCipher encrypts it, with the raw key for info `"j23n-sync/1/local/database"`. That includes its write-ahead log.
- **Blobs** are files in `blobs/`, named `<writer>-<random>`, with `.part` while they come down. A file is the blob's chunks one after another. Each is sealed with AES-256-GCM under the key for info `"j23n-sync/1/local/blob/<writer>-<random>"`, authenticating its number in decimal, and stored as nonce, ciphertext and tag. So each part of a video can be read on its own, and a file that was changed, cut short or swapped is noticed.
- The app sees decrypted content in memory, or in a file that it exports itself.

Without the local key the folder can't be read. A device that finds one it can't open changes nothing and says so. That happens when the folder comes to another device, by a backup or Migration Assistant, because the key never leaves its own. The person then deletes the folder and joins again. Edits that hadn't gone out are lost with it.

## Keys

No cryptography is written here. Everything comes from CryptoKit, or [swift-crypto](https://github.com/apple/swift-crypto) on Linux. How the pieces fit together is ours, and is what a reviewer should look at.

| Key | What it is | Where it lives |
| --- | --- | --- |
| Vault key | 32 random bytes. A new one replaces it whenever a keyring version removes a device, changes the recovery code, is signed by the recovery key, or makes a change again after a fork. Its key ID is the first 8 bytes of `HKDF-SHA256(vault key, salt: vault ID, info: "j23n-sync/1/key-id")`. | In the keyring, sealed to each device and to the recovery key. Earlier vault keys are sealed under the current one. |
| Object key | 32 random bytes per object, for AES-256-GCM. Wrapped with AES-KW (RFC 3394) under `HKDF-SHA256(vault key, salt: vault ID, info: "j23n-sync/1/wrap")`. | In the object's header |
| Device keys | X-Wing (ML-KEM-768 with X25519) for receiving the vault key with HPKE, and ML-DSA-65 and P-256 for signing. A signature counts only if both verify. | Signing keys in the Secure Enclave where there is one. The X-Wing seed and any software signing key in the app's `SecretStore`: the Keychain, `AfterFirstUnlockThisDeviceOnly`, not synchronized. |
| Local key | 32 random bytes ("On the device"). | In the same `SecretStore` |
| Recovery key | The same three kinds of key, derived from the recovery code: `HKDF-SHA256(code, salt: app ID, info: "j23n-sync/1/recovery/<part>")`, where the part is `x-wing`, `ml-dsa`, or `p256/<attempt>` with attempts from 0 until the bytes make a valid P-256 key. Each output is 32 bytes. | Nowhere. The person keeps the code. |
| Pairing key | `HKDF-SHA256(code, salt: app ID, info: "j23n-sync/1/pair/<purpose>")` | Nowhere. The code lives ten minutes. |

The **app ID** is the app's bundle ID, the keyring's `app`. HPKE uses the ciphersuite `XWingMLKEM768X25519_SHA256_AES_GCM_256`, with info `"j23n-sync/1/vault-key"` and the authenticated data `<vault ID>|<recipient>|<key ID in hex>`.

**Codes.** Both codes use the 32 characters `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`. Spaces and dashes are ignored and lowercase is accepted. A code goes into HKDF as its characters, uppercase, without spaces, in UTF-8.

- The **recovery code** is 30 random characters (150 bits) and 2 check characters, the first two bytes of `SHA-256("j23n-sync/1/recovery-check/" + the 30)`, each mod 32. All 32 characters go into HKDF. It's shown as eight groups of four.
- The **pairing code** is 20 random characters (100 bits), shown as five groups of four and as a QR code holding `j23n-pair:<app ID>:<the 20>`. It works once, for ten minutes.

## Sealed objects

Every object except `keys/` and `pair/` is sealed in the same way. Blobs skip steps 1 and 2.

1. **Encode** the value as a binary property list ("Encodings"). Compress it with zlib: 4 bytes of original size, big-endian, then a zlib stream (RFC 1950). A reader refuses more than 256 MB.
2. **Sign** it. The envelope is `{signer, keyring, signatures, body}`: the signer's device ID, the ID of the keyring version it follows, the two signatures and the compressed body. Both signatures cover `"j23n-sync/1/object\0" + name + "\0" + keyring (32 bytes) + body`.
3. **Pad** it. The padded plaintext is its length (4 bytes, big-endian), the content, then zeros: up to 4 KiB in all, or above that up to the next multiple of 2^(⌊log2 n⌋ − 3) bytes, where n is the length before padding. That adds at most 12.5%.
4. **Encrypt** it with a new object key:

```
"JSY1"            4 bytes   magic and sealing format
key ID            8 bytes   which vault key wraps the object key
wrapped key      40 bytes   AES-KW of the object key
nonce            12 bytes ┐
ciphertext        n bytes ├ AES-256-GCM, authenticating the 52 header bytes + the object's name
tag              16 bytes ┘
```

The authenticated and signed name is the one inside the vault, without the vault ID (`log/<device>/<n>/<random>`). The vault is bound by the HKDF salt and the HPKE data. A value that was signed is carried as its bytes and never encoded again. Unknown fields in a decoded value are ignored.

The keyring's `details` are sealed with steps 3 and 4, and its `earlier` keys with step 4 alone. The keyring's own signature covers both.

## The keyring

The keyring says who is in the vault. It's stored in plain view, signed, because a new device must be able to check it before it has any key.

```
Signed  { payload: bytes, signatures, recoveryProof? }
          signatures over "j23n-sync/1/keyring\0" + payload
Payload { format, app, vault, version, parent, signer, createdAt,
          devices: [{id, keys, addedAt}],
          removed: [{id, keys, lastLog}],
          recovery: public keys,
          keyID, vaultKeys: [{recipient, key}],
          earlier: [{keyID, key}],
          details: sealed {device ID: {name, kind}} }
```

- A version's **ID** is the SHA-256 of its payload bytes, and it's stored as `keys/<version>/<ID in hex>`. A device ignores an object whose payload doesn't hash to the ID in its name.
- Versions are never deleted, and every device keeps every valid one it has seen.
- `format` is the protocol version. `vault` is a lowercase UUID, made once. `parent` is the parent version's ID, empty in version 1. `signer` is a device ID, or `recovery`.
- `vaultKeys` holds the current vault key sealed to each device and to `recovery`. `earlier` holds every older vault key the signer knows of, those of versions that lost included, sealed under the current one with the name `earlier/<key ID in hex>`. A reader skips one that doesn't open.
- `details` holds the devices' names, padded and sealed under the name `details/<version number>`.
- `recoveryProof` is a signature by the recovery key named in the payload. It's on version 1 and on every version that changes `recovery`, so a recovery code can tell the real vault from one the store made up.

### Checking a version

Version 1 has one device, which signed it, no removed ones, an empty parent and a valid `recoveryProof`.

A version C is a valid child of version P when:

1. `C.vault` and `C.app` are P's, `C.format` is P's or higher, `C.version` is `P.version + 1`, and `C.parent` is P's ID.
2. Its signer is a device in `P.devices` or `recovery`, and both signatures verify with that signer's keys in P.
3. Every ID in `C.devices` is a lowercase UUID, and no ID is in it twice, in `C.removed` twice, or in both.
4. Everything in `P.removed` is in `C.removed`, unchanged. Every device of P is in `C.devices` or `C.removed`, with the same keys. Whatever else is in `C.removed` was in `P.devices`.
5. If C removes a device or changes `recovery`, its key ID isn't P's.
6. If C changes `recovery`, it is signed by `recovery` (P's), and its `recoveryProof` verifies with the new recovery key.
7. `C.vaultKeys` names every device in `C.devices` and `recovery`, each once, and nobody else. The same holds for version 1.

A version that fails is ignored. A device can't tell that a key sealed to someone else is wrong. A device that finds its own wrong stops and says that the version is damaged, and recovery goes back to the newest version that the recovery key opens.

Numbers from other devices, such as `lastLog`, count only from 0 to 2^40, so that adding them up can't overflow.

### Forks

Two devices can change the keyring at once, so a version can have more than one valid child. Every device starts at version 1 and picks among the children of each version it comes to, until it reaches one without children.

A child's **side** is the child and everything that descends from it. Of each side a device knows:

- its **signers**. A signature by a recovery key counts as that key's.
- whom it **removed**: every device that a version on it removes, other than its own signer, and every recovery key that one replaces. A device that takes a new ID ("Starting over") removes itself, which doesn't count.
- its **followers**: the devices that signed a version on it or acknowledged one, among those that the parent lists.

The choice, from the versions and acknowledgments alone:

1. If the parent's recovery key signed a version on any side, only such sides are candidates.
2. A side is out when another candidate removed one of its signers. When the two did that to each other, only the one that fewer devices follow is out. So a device that's being removed can't undo its removal, or that of an earlier version, however late it writes.
3. Of the sides that stand, or of all when none does, the one with the most followers wins, and then the one whose first version has the lowest ID.
4. There is no winner when the best and another that as many follow removed each other's signers, or when none stands and as many follow another as the best.

**Staying.** A device that already follows a side doesn't always go to the winner:

- When there is no winner, it stays.
- When the versions it follows removed someone who signed on the winner's side, it stays. Otherwise whoever was removed could come back by making up a side with devices of their own. The recovery key ends this: when it signed on the winner's side and not on its own, the device goes there.

It goes on syncing either way, and reports the keyring as **disputed**. The others may follow the other side. The recovery code on a device of the right side settles it, because a version it signs goes there. A device that follows neither side, such as a new one or one that recovers, stops where there is no winner.

**Acknowledgments.** A device that has read what it needs under a version writes `ack/<device>/<version ID>`, once. Nobody deletes one. It counts when a device that the version lists signed it. An acknowledgment may be sealed under a key its reader doesn't have yet; then it waits.

**After losing.** A device keeps each change it made until every device of that version has acknowledged it or a later one. A device whose keyring write failed can't know whether it arrived. It keeps the change for 30 days without making it again, and treats it like any other once the version shows up. If the version lost, the device makes the change again on top of the winner, with a new vault key, and puts the losing version's key in `earlier`. A change that makes no sense any more is dropped, but if the winner's devices lack the losing key, a version without a change passes it on. Devices keep the vault keys of losing versions that they can open, for reading. A removal must not get lost with the device that made it: after a day, any device makes a removal again that is in a losing version, was signed by a device that is still in the vault, and removed one that still is. A change of the recovery code isn't made again, because no device keeps the code.

**Left out.** A device that the followed version neither lists nor removes was added by a version that lost. It stops writing to the store and waits until the device that added it does so again. If that device was itself removed or lost, the person adds it again. What it wrote counts once it's in; another device that already read some of it passes that on as its own edits.

An earlier design made a version final once every device had acknowledged it. Two devices that see different acknowledgments can then each finish on a side of their own, for good. Nothing here is final for that reason.

### Two vaults

If two devices set up a vault at the same time, there are two. For a day after setting one up, a device looks for another on each sync and reports it. The app asks the person whether another of their devices is setting up sync. If they say yes, the vault whose version 1 has the higher ID gives way: its device joins the other vault by pairing and takes its entities along. The app tells the person that this vault's recovery code is void. A device never switches vaults by itself, so the store can't move it by making up a vault.

## Objects in the store

| Name | Holds | Counts only when signed by |
| --- | --- | --- |
| `keys/<version>/<ID>` | A keyring version | See "Checking a version" |
| `ack/<device>/<version ID>` | That the device follows that keyring version | That device, listed in that version |
| `log/<device>/<n>/<random>` | Edits made on one device, numbered from 1 with no gaps | That device, while it's current |
| `snap/<device>/<random>/<k>` | Part `k`, from 1, of every entity at one point | That device, while it's current |
| `snap/<device>/<random>/index` | What the snapshot covers | The same |
| `seen/<device>/<n>` | How far that device has read | That device, while it's current |
| `blob/<writer>/<random>/<k>` | A chunk of a blob, or the hashes of its chunks | Nobody: a document's reference has its hash |
| `pair/<place>/<commit, offer, request or reply>` | The messages that add a device | Nobody: they're protected with the pairing code |

- In the store, the vault's ID follows the first part of the name: `keys/1/…` is stored as `keys/<vault ID>/1/…`. So listing `keys/` finds every vault without listing everything. Pairing messages are outside any vault.
- An object is never changed, only created or deleted.
- Names use lowercase letters, digits, `-` and `/`. A name that doesn't fit is ignored, iCloud Drive's conflict copies among them. `<random>` is a lowercase UUID. Numbers are written without leading zeros.
- A log's `<random>` is chosen when the log is made, so sending it again uses the same name. Two logs with the same device and number, both signed by it, mean that device's database went back. Readers stop there until the keyring removes the old ID.
- An object that opens but fails its check isn't applied, and the sync report lists it. A log that can't be applied stops that device's log there.
- Anyone who can write to the store can put something under any name. What a device didn't sign says nothing about it: readers go by the log with that number that it did sign, and by the newest read marker that opens. A device that finds such junk under a name it's about to write deletes it.
- An object that names a keyring version the device hasn't seen, or a key it doesn't have, means the store hasn't shown everything. The device then writes nothing until it does.

### Bodies

```
Log           { after: {device: n}, operations: [{entity, changes?, heads?, tombstones?}] }
SnapshotPart  { entities: [{entity, document, tombstones?}] }
SnapshotIndex { covers: {device: n}, at, parts, dropped: [blob reference], erased: 16 bytes each }
Seen          { applied: {device: n}, keyring, at, formats: [n] }
Ack           { version, id }
```

- `after` is how far the writer had read every other device's log when it wrote this one. A reader applies log `n` of a device after its log `n − 1`, and after it has read every other current device's log as far as `after` says, and a removed one's up to `lastLog`.
- `changes` are the bytes of Automerge's `encodeChangesSince`, and `heads` the document's heads with them. A reader that doesn't have those heads afterwards misses something the changes build on. It doesn't apply that log and tries the snapshots. That may be a log that doesn't count, such as one of a removed device past its `lastLog`. Then the reader waits: the writer sends everything again, and a snapshot, once it sees the same keyring ("Surplus"). A reader never says that it has read a log that it couldn't apply whole. The one exception is a log of a device that it's about to remove: it leaves out what builds on logs that don't count, so that the rest of that log isn't lost.
- A snapshot's parts are about 4 MB each, before compression. They go up before the index and are deleted before it, so a snapshot whose index is there and whose parts aren't is on its way out. `erased` holds the erased names, as the UUIDs' bytes, joined.
- `covers` is how far the snapshot's writer had read every log, its own included. A device that applies it treats those logs as read.
- A read marker's `applied` includes the writer's own latest log.

## Syncing

A sync is one pass through these steps. Each step is saved in one transaction with what it did, so stopping anywhere loses nothing. Objects waiting to go up sit in an outbox as names and plain bodies. They're signed and sealed only when they're uploaded, with the keyring version the device follows then.

1. **Keyring.** Read new versions and acknowledgments, and follow the version that wins. If it removes this device, stop and say so. If the version this device follows is gone from the store, stop and say so. Make changes that lost again.
2. **Read markers and snapshot indexes** of the current devices.
3. **Went back?** If anything shows that this device's database went back, for example to a backup, start over ("Starting over").
4. **Logs.** Apply the other devices' logs in order. A device that has read nothing yet applies the snapshots first, and so does one that can't go on because a log is gone. Snapshots that cover something new are applied newest first.
5. **Surplus.** If this device has read logs that don't count, those of a removed device past its `lastLog` or of a device whose addition lost, it sends every entity again as its own edits. It also writes a snapshot, for those that can't read past one of its logs that builds on them.
6. **Stop here** if something is still missing: a keyring version, or, on a new device, what the device that added it had read.
7. **Write** an acknowledgment, the edits in logs of about 1 MB, and a read marker if anything changed. Upload the outbox. When an object already exists, read it back: if it's this device's with the same body, it was sent before. Otherwise this device's database went back.
8. **Clean up:** erase, collect blobs, write a snapshot if one is due, delete what nobody needs.

Blobs go up and down in calls of their own, so a long video never holds up an edit.

**A snapshot is due** when there is none, when it's the only way to pass on a removed device's logs, when logs that followed the newest one are gone, after 64 logs that it doesn't cover (64 for each of its parts, up to 16), after 30 days if anything isn't covered, for the surplus above, and a day after the last one if this device knows an erased name that no snapshot lists. Its writer reads it back before it deletes the ones it covers. It keeps one that lists an erased name that its own doesn't. When it can't read its own back for a day, or another snapshot covers the same, it gives it up. A device that compares `covers` leaves out the logs that don't count: those of a removed device past its `lastLog`, or of a device whose addition lost. Otherwise a snapshot from before a removal would seem to hold something the later ones lack, and stay for good with everything erased since. The newest snapshot is the one whose `covers` adds up to the most, then the one with the lowest name.

**What's deleted:**

- A current device's log once the newest snapshot covers it and every current device has read it.
- A removed device's logs up to `lastLog` once the newest snapshot covers them. Those that don't count stay for 30 days after this device began to follow its keyring version, because the device may have taken a new ID and still be looking for them ("Starting over"). The same goes for blobs that only they refer to.
- A device's own older read markers, and those of removed devices.
- Snapshots of removed devices, once the newest covers their logs.

**Quiet devices.** A device that hasn't written a read marker for 14 days is reported. It holds up erasing, collecting and deleting logs. After 90 days the app offers to remove it.

**What the app hears.** An entity that another device changed or deleted is in every sync report until the app says that it has handled it. So nothing is missed when a sync fails halfway or the app stops.

The store's listing may be incomplete for a while. A step that finds less than it expects tries again on the next sync.

### Starting over

A device's database went back when the store shows a log, read marker or snapshot of its own that it doesn't know, two logs that it signed share a number, another device's log or marker names a log of its own that it doesn't know, or the store holds something else that it signed under a name it's about to write. Something it can't open yet doesn't count, but until it can, it writes nothing.

1. It makes a new device ID and keys. It reads everything into a new copy, its own old logs up to `lastLog` included. `lastLog` is the last of its logs that everyone can read: those a snapshot covers and the ones after, up to a number that's missing or was used twice. It writes a snapshot of that copy, signed by the new ID and sealed under the keyring version it follows, which the others ignore for now. Then it writes a keyring version, signed with its old keys, that removes the old ID and adds the new one. In this order, the snapshots and logs of the old ID, which stop counting, are never the only ones.
2. It reads everything again under the new ID.
3. It merges in the entities that had edits after `lastLog`, and sends them as its own.
4. For 60 days, on each sync, it looks for logs of its old ID that don't count, reads the edits it no longer has from them, and sends those as its own. The store may show them late.

When the folder goes back to before the device took a new ID, the old ID's keys are gone. Then it keeps its entities but isn't in the vault. When it joins the same vault again, it keeps the edits that hadn't gone out.

## Adding a device

The two devices talk through four messages at `pair/<place>/`, each sealed with AES-256-GCM under its own pairing key (`commit`, `offer`, `request`, `reply`), authenticating its name, and stored as nonce, ciphertext and tag. `place` is the first 16 bytes, in hex, of the pairing key `place`.

1. A device in the vault (the **offering device**) shows a pairing code.
2. The new device makes its keys, a new device ID and a random 32-byte nonce. It builds its request but doesn't send it yet. It writes `commit`: the SHA-256 of the request's encoded bytes.
3. The offering device writes `offer`: the vault ID, the ID of the keyring version it follows, and its own random 32-byte nonce. It accepts no other commitment for this code.
4. The new device writes `request`. It accepts no other offer.
5. The offering device checks that the request hashes to `commit`, and that the device ID is a lowercase UUID that isn't in `devices` or `removed`.
6. Both devices show a **confirmation number**: the first 4 bytes of `SHA-256("j23n-sync/1/pair/confirm\0" + offer bytes + request bytes)`, over the encoded bytes before sealing, as a big-endian number, mod 1,000,000, in six digits. The person compares them and confirms **on both devices**.
7. The offering device syncs. If the offered version lost meanwhile, the code is void. It writes a keyring version that adds the device, then `reply`: that version's number and ID, the new device's public keys, and how far it has read every log.
8. The new device checks that the reply names its own keys, that the version is in the offer's vault and descends from the offer's version, and every version back to version 1. It joins, and may edit entities once it has read as far as the reply says.

Each side commits to what it sends before it sees what the other sends. Someone who has the code and can write to the store can't steer either number, so the two match by chance only, one time in a million. The confirmation on the new device keeps it out of an attacker's vault, and the one on the offering device keeps an attacker's device out of this one.

The code never goes through the store. With 100 bits, the store can't work it out from the place name within ten minutes, and someone who works it out later finds public keys and a device name.

## Removing a device

1. The removing device syncs first, to read what it can of what the other device wrote.
2. It makes sure that a snapshot by another device covers what the removed one wrote and what its snapshots cover, because neither counts afterwards. If there is none, it writes one.
3. It writes a keyring version that moves the device to `removed`, with `lastLog` set to the last of its logs that this device has read, and a new vault key.

The other devices get those edits from the snapshot, because they don't read a removed device's logs any more. This works while the removed device holds everyone up by naming a keyring version that nobody has.

## Recovery

When every device is lost, the recovery code opens the vault.

1. Derive the recovery keys from the code.
2. Find the newest version whose `recovery` matches those keys and whose `recoveryProof` verifies. The store can't make one up, and through `parent` it vouches for every version before it. Follow the versions as every device does. A device that is in the vault stays on its side. If the winner has another recovery key, or doesn't descend from that version, the code doesn't open the vault. A device from outside stops where there is no winner, and where a version has a newer `format`. If the person accepts losses, it goes on from the version before.
3. Open the vault key sealed to `recovery`, and with it the earlier keys. If it doesn't open, go back to the newest version where it does.
4. Read everything. If read markers, or the `lastLog` of removed devices, show logs that can't be read, stop, unless the person accepts losing them. When they do and no other device is kept, what can't be applied is left out and the rest is read.
5. Make a new device. Build the version, signed by `recovery` with a new vault key, that adds it and removes the others, except those the person keeps.
6. Write a snapshot signed by the new device, and then the version. In this order, stopping in between leaves the vault as it was.

**Changing the code.** The person enters the current code on a device. The device writes a version signed by `recovery` with the new recovery keys, a `recoveryProof` by them, and a new vault key. The old code then opens only what was written before. Needing the current code means a stolen device can't lock the person out.

**Losing the code.** A lost code can't be replaced in the same vault. A device sets up another vault from its own copy, and the others join it.

## Format versions

- The keyring's `format` is the version of this protocol the vault uses. A device that doesn't know it stops syncing and asks the person to update the app. A removed or stolen device can claim one too, so recovery can go back to before it.
- Each read marker lists in `formats` the versions its device can use. A future app raises `format` only when every current device's latest marker lists the new version. Format 1 has no step for it.
- A change that a device of the current format couldn't read needs a new format version. Adding a field that readers may ignore doesn't.
- The magic `JSY1` names the sealing format.

## Encodings

Values are binary property lists, as Swift's `PropertyListEncoder` writes them with `outputFormat = .binary`. `?` marks a key that's left out when it has no value.

```
PublicKeys     { agreement: data, mldsa: data, p256: data }
Signatures     { mldsa: data, p256: data }
SealedKey      { encapsulated: data, ciphertext: data }
Device         { id: string, keys: PublicKeys, addedAt: date }
Removed        { id: string, keys: PublicKeys, lastLog: integer }
Details        { name: string, kind: string }                  kind: such as "mac", "iphone" or "ipad"
Signed         { payload: data, signatures: Signatures, recoveryProof?: Signatures }
Payload        { format: integer, app: string, vault: string, version: integer, parent: data,
                 signer: string, createdAt: date, devices: [Device], removed: [Removed], recovery: PublicKeys,
                 keyID: data, vaultKeys: [{recipient: string, key: SealedKey}],
                 earlier: [{keyID: data, key: data}], details: data }
Envelope       { signer: string, keyring: data, signatures: Signatures, body: data }
Log            { after: {string: integer}, operations: [Operation] }
Operation      { entity: string, changes?: data, heads?: data, tombstones?: [Tombstone] }
Tombstone      { heads: data, at: date, device: string }
SnapshotIndex  { covers: {string: integer}, at: date, parts: integer, dropped: [string],
                 erased: data }
SnapshotPart   { entities: [{entity: string, document: data, tombstones?: [Tombstone]}] }
Seen           { applied: {string: integer}, keyring: data, at: date, formats: [integer] }
Ack            { version: integer, id: data }
PairCommit     { hash: data }
PairOffer      { vault: string, keyring: data, nonce: data }
PairRequest    { device: Device, details: Details, nonce: data }
PairReply      { version: integer, id: data, requester: PublicKeys, applied: {string: integer} }
```

- **Keys:** `agreement` is X-Wing's raw public key, `mldsa` ML-DSA-65's raw public key, and `p256` the uncompressed X9.63 point (65 bytes). Private keys made from a seed use the 32-byte seed form.
- **Signatures:** `mldsa` is pure ML-DSA-65 with an empty context. `p256` is ECDSA with SHA-256, as raw `r ‖ s` (64 bytes). `recoveryProof` signs the same bytes as the keyring's own signatures.
- **Strings** go into HKDF salts, HPKE data and signed messages as UTF-8. Hex is lowercase. The signer and recipient for the recovery key is the literal `recovery`.
- **Automerge:** `heads` is the document's change hashes, sorted, 32 bytes each, joined. `document` is Automerge's `save()`.
- **Dates** are property list dates.

## The store

A store lists, reads, creates and deletes objects by name (`ObjectStore`). It may show objects late, in any order, and need not refuse to create a name that exists: keyring versions are named by their hash, logs and snapshots carry a random part, and pairing messages are checked by both sides. It must never show half an object.

| Store | Notes |
| --- | --- |
| A folder (`FolderObjectStore`) | Files are written beside their name, then hard-linked into place. For iCloud Drive the app passes a `FolderAccess` that coordinates access and downloads files first, for a folder outside `Documents/`. SyncKit doesn't include one yet. |
| CloudKit, the private database | Not built yet. One record per object, with an asset for bigger ones. |

Deleted objects may stay with the store for a while; iCloud Drive keeps some for up to 30 days. They're sealed, so this matters only if a vault key leaks later.

## Known limits

- **Two devices that remove each other** each go on with their own list of devices until the person enters the recovery code on one of them. A thief with one of two devices can force this. They can't win it.
- **Two devices that each change the recovery code** before they see the other's change stay apart too, and no code settles it. The person starts one of them from nothing and has it join the other.
- **A new device during a dispute** joins the side of the device that adds it. Recovering on a device from outside needs `acceptingLosses`, and goes on from before the fork, so what either side wrote since must come in through a device.
- **Junk can stop sync.** Something that names a key nobody has looks like an object that came early, so devices wait for the key. Whoever can write to the store could also delete everything in it. Nobody loses anything on their devices.
- **A device in the vault is trusted.** It can delete entities, and claim that its snapshot covers logs it doesn't, so that others skip them.
- **A deletion can be lost with a backup.** If a device deleted an entity, went back to a backup from before it, and the store lost the log with the deletion, the entity is alive again.
- **An entity deleted from two histories.** An edit that hadn't gone out when the backup was made may come back for an entity that was since deleted and has a natural key. One with a random name stays erased.
- **An edit that builds on a removed device's last edits** can't be read by the others until the device that wrote it syncs again. If that one is removed or lost before, the edit is lost too.
- **A stopped recovery** leaves a snapshot nobody reads.
- **A device that's lost for good** and never removed holds up erasing. So does the old ID of a device that joined again as a new one. The person removes it from the list.
- **Undo** can't bring back a blob that was collected on every device that had its file.
- **Size.** Every device has every entity, and every snapshot holds all of them. A document of 100 MB or more is refused. Blobs go up one chunk at a time.

## Differences from the first design

apple-ci's `docs/encrypted-sync.md` describes the design this one started from. These are the differences:

| First design | Here | Why |
| --- | --- | --- |
| A version is final once every device acknowledged it | No version is final; the choice always starts at version 1 | Two sides could each become final, on different devices |
| At a fork, the lowest ID wins unless a side removes the other's signer | What more devices follow wins, and a device never goes to a side of someone it saw removed | A device that was removed could write a late version next to the one that added its remover, and take the vault back |
| The signer is outside what's hashed | It's in the payload | One version could be signed again by someone else under the same ID |
| Versions are written again for good, with codes kept for it | The recovery code is never stored | A stolen device's Keychain held it |
| The Automerge actor is the device ID | Random at every start | A database that went back would make different changes with the same name |
| A device that starts over notes values and writes them again | It merges its documents | Nothing is lost, and text merges |
| Snapshots are one object, and don't say what was erased | Parts, and an index with the names of erased entities | Size; and an older snapshot could bring an erased entity back |
| App streams for large data | Blobs | Any device can add one, and they are collected |
| The new device joins on its own | The person confirms on both devices | The new device could land in an attacker's vault |
| The vault's ID comes first in names | After the first part | Finding vaults without listing every object |
| A vault can be closed | It can't | A stolen device could close it |
