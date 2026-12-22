import Automerge
import Crypto
import Foundation

/// Large files (docs/FORMAT.md, "Blobs"). A document refers to a blob; its
/// content goes up and down apart from the logs, so a long video never holds
/// up an edit.
extension SyncEngine {
    static func blobFile(_ folder: URL, _ name: String) -> URL { folder.appendingPathComponent("blobs/" + name) }
    private func file(_ reference: BlobReference) -> URL { Self.blobFile(folder, reference.fileName) }

    func removeFile(of reference: BlobReference) {
        try? FileManager.default.removeItem(at: file(reference))
        try? FileManager.default.removeItem(at: Self.blobFile(folder, reference.fileName + ".part"))
    }

    /// Deletes files of blobs that nothing here knows, left by a stop.
    /// `attaching` are those that nothing refers to yet.
    /// What it can't delete now goes another time.
    static func sweepBlobs(folder: URL, _ replica: Replica, besides attaching: Set<String>) {
        guard let blobs = try? replica.referencedBlobs() + replica.droppedBlobs().map(\.blob),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("blobs").path) else { return }
        let known = Set(blobs.compactMap { BlobReference($0)?.fileName }).union(attaching)
        for name in names
            where !known.contains(name.hasSuffix(".part") ? String(name.dropLast(5)) : name) {
            try? FileManager.default.removeItem(at: blobFile(folder, name))
        }
    }

    // MARK: Adding and finding

    /// Copies a file into SyncKit's folder and makes the entity's field
    /// `blob.<name>` refer to it, in place of what it referred to. Call
    /// ``uploadBlobs()`` to send it.
    @discardableResult
    public nonisolated func attach(_ source: URL, to id: EntityID, as name: String) async throws -> BlobReference {
        let random = UUID().uuidString.lowercased(), writer = await beginAttaching(random)
        let copy = Self.blobFile(folder, "\(writer)-\(random)")
        do {
            try FileManager.default.copyItem(at: source.resolvingSymlinksInPath(), to: copy)
            let (hashes, size) = try Self.readHashes(copy)
            // The database survives a power cut, so its files must too.
            try syncToDisk(copy)
            try syncToDisk(copy.deletingLastPathComponent())
            let reference = BlobReference(writer: writer, random: random, size: size, chunkHashes: hashes)
            try await refer(id, name, to: reference, hashes: hashes.reduce(Data(), +))
            return reference
        } catch {
            await stopAttaching(writer, random)
            throw error
        }
    }

    private func beginAttaching(_ random: String) -> String {
        attaching.insert("\(device)-\(random)")
        return device
    }

    private func stopAttaching(_ writer: String, _ random: String) {
        attaching.remove("\(writer)-\(random)")
        try? FileManager.default.removeItem(at: Self.blobFile(folder, "\(writer)-\(random)"))
    }

    /// The hash of each chunk of a file, and its size.
    private static func readHashes(_ file: URL) throws -> (hashes: [Data], size: Int) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hashes: [Data] = [], size = 0
        // Foundation holds on to each chunk until the pool drains.
        while try releasing({
            guard let chunk = try handle.read(upToCount: BlobReference.chunkSize), !chunk.isEmpty else { return false }
            hashes.append(Data(SHA256.hash(data: chunk)))
            size += chunk.count
            return true
        }) {}
        return (hashes.isEmpty ? [Data(SHA256.hash(data: Data()))] : hashes, size)
    }

    private func refer(_ id: EntityID, _ name: String, to reference: BlobReference, hashes: Data) throws {
        try requireEditing()
        try main.change { state in
            try edit(id, &state) { document in
                try document.put(obj: .ROOT, key: BlobReference.fieldPrefix + name, value: .String(reference.description))
            }
            try main.addUpload(reference.description, hashes: hashes)
        }
        attaching.remove(reference.fileName)
        try freeWhatIsGone()
    }

    /// The blobs an entity refers to, by name. To drop one, delete the field
    /// `blob.<name>` in an edit. Copy a field's text to refer to the same blob
    /// from another entity.
    public func blobs(of id: EntityID) throws -> [String: BlobReference] {
        try read(id) { document in
            var result: [String: BlobReference] = [:]
            for key in document.keys(obj: .ROOT) where key.hasPrefix(BlobReference.fieldPrefix) {
                guard case .Scalar(.String(let text))? = try document.get(obj: .ROOT, key: key), let reference = BlobReference(text) else { continue }
                result[String(key.dropFirst(BlobReference.fieldPrefix.count))] = reference
            }
            return result
        } ?? [:]
    }

    /// The blob's content on this device, if it's here. Don't change the file.
    public func localFile(of reference: BlobReference) -> URL? {
        let url = file(reference)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The blobs that some entity refers to and that aren't on this device.
    public func blobsElsewhere() throws -> [BlobReference] {
        try main.referencedBlobs().compactMap { BlobReference($0) }.filter { localFile(of: $0) == nil }
    }

    /// The blobs that haven't all gone up.
    public func blobsToUpload() throws -> [BlobReference] { try main.blobUploads().compactMap { BlobReference($0) } }

    /// Frees the space of a blob's content on this device. The store then may
    /// hold the only copy. Returns `false`, and keeps it, until all of it has
    /// gone up and another device, if there is one, has read what refers to
    /// it: until then nobody else would keep it in the store. Nor while another
    /// device may still delete it from there.
    @discardableResult
    public func evict(_ reference: BlobReference) throws -> Bool {
        let blob = reference.description
        guard phase == .on, !state.isLeftOut, !state.isDisputed, state.rebuild == nil, state.replacing == nil, let session, session.ring.isCurrent(device),
              try main.upload(blob) == nil, try !main.isRestored(blob), let log = try main.lastLog(referringTo: blob) else { return false }
        let others = session.ring.devices.map(\.id).filter { $0 != device }
        guard log == 0 || others.isEmpty || others.contains(where: { other in
            guard let marker = state.seen[other]?.body else { return false }
            return marker.keyring == session.ring.id && marker.applied[device] ?? 0 >= log
        }) else { return false }
        try? FileManager.default.removeItem(at: file(reference))
        return true
    }

    // MARK: Going up and down

    /// Sends the blobs that haven't gone up, in the order they were added.
    /// Goes on where it stopped, so cancel it at any time. Returns how many it
    /// finished.
    ///
    /// Sync first: a blob whose document isn't in the store yet only takes up
    /// space there. When the content of some is gone or was changed, the
    /// others still go up, and then it throws ``SyncError/contentLost(_:)``.
    @discardableResult
    public func uploadBlobs() async throws -> Int {
        guard uploading == nil else { return 0 }
        defer { uploading = nil }
        var finished = 0, lost: (any Error)?
        for blob in try main.blobUploads() {
            guard let reference = BlobReference(blob) else { continue }
            uploading = reference
            do { if try await upload(reference) { finished += 1 } } catch SyncError.contentLost { lost = lost ?? SyncError.contentLost(reference) }
        }
        if let lost { throw lost }
        return finished
    }

    /// The vault to upload to, while this device may.
    private var uploadSession: Session? {
        guard phase == .on, !state.isLeftOut, state.rebuild == nil, state.replacing == nil, let session, session.ring.isCurrent(device) else { return nil }
        return session
    }

    /// Returns whether all of it is in the store. The vault, the keyring or
    /// the document may change while a chunk goes up, so nothing is taken
    /// from before.
    private func upload(_ reference: BlobReference) async throws -> Bool {
        let blob = reference.description, vault = state.vault
        var hashes = try main.upload(blob)?.hashes ?? Data()
        if hashes.count != reference.chunks * 32 { hashes = try await Self.hashes(of: reference, in: file(reference)) }
        var inStore: Set<String> = []
        func next() throws -> Int? {
            guard state.vault == vault, try main.isReferenced(blob) else { return nil }
            return try main.upload(blob)?.next
        }
        guard var expected = try next() else { return false }
        if expected < 0 {
            guard let session = uploadSession else { return false }
            // All of it may be there already, from before this device started
            // over or was added again.
            let first = reference.objectName(1)
            inStore = Set(try await session.objects.list(String(first.prefix(through: first.lastIndex(of: "/") ?? first.startIndex))))
            guard try next() == expected else { return false }
            expected = reference.chunks > 1 ? 0 : 1
            try main.change { _ in try main.setUpload(blob, next: expected, hashes: hashes) }
        }
        while true {
            try Task.checkCancellation()
            let name = reference.objectName(expected)
            if !inStore.contains(name) {
                let content = try await expected == 0 ? hashes : Self.chunk(expected, of: reference, in: file(reference), hashes)
                guard let session = uploadSession, try next() == expected else { return false }
                // Sent just before the app stopped, if it exists.
                do { try await session.objects.create(name, session.ring.sealer.seal(content, name: name)) } catch ObjectStoreError.alreadyExists {}
            }
            guard try next() == expected else { return false }
            expected += 1
            try main.change { _ in
                if expected > reference.chunks { try main.finishUpload(blob) } else { try main.setUpload(blob, next: expected, hashes: hashes) }
            }
            if expected > reference.chunks { return true }
        }
    }

    /// Reads a chunk, away from the actor, and checks that it's what the
    /// reference says.
    private nonisolated static func chunk(_ number: Int, of reference: BlobReference, in file: URL, _ hashes: Data) async throws -> Data {
        var content: Data?
        if let handle = try? FileHandle(forReadingFrom: file) {
            defer { try? handle.close() }
            try? handle.seek(toOffset: UInt64((number - 1) * BlobReference.chunkSize))
            content = reference.size == 0 ? Data() : try? handle.read(upToCount: BlobReference.chunkSize)
        }
        guard let content, Data(SHA256.hash(data: content)) == hashes.dropFirst((number - 1) * 32).prefix(32) else { throw SyncError.contentLost(reference) }
        return content
    }

    private nonisolated static func hashes(of reference: BlobReference, in file: URL) async throws -> Data {
        guard let hashes = try? readHashes(file).hashes, BlobReference.hash(hashes) == reference.hash else { throw SyncError.contentLost(reference) }
        return hashes.reduce(Data(), +)
    }

    /// The blob's content, fetched from the store if it isn't here, and
    /// checked against the reference. Goes on where it stopped. Two calls for
    /// one blob share the work, which stops when both are cancelled.
    ///
    /// Throws ``SyncError/notUploadedYet(_:)`` while the device that added it
    /// hasn't sent all of it.
    public func download(_ reference: BlobReference) async throws -> URL {
        while let old = downloads[reference], old.isCancelled {
            _ = try? await old.task.value
            if downloads[reference]?.id == old.id { downloads[reference] = nil }
        }
        if let local = localFile(of: reference) { return local }
        let download = downloads[reference] ?? Download(task: Task { try await fetch(reference) })
        downloads[reference, default: download].waiting += 1
        defer { leave(reference, download.id, isDone: true) }
        return try await withTaskCancellationHandler { try await download.task.value } onCancel: { Task { await leave(reference, download.id, isDone: false) } }
    }

    private func leave(_ reference: BlobReference, _ id: UUID, isDone: Bool) {
        guard var download = downloads[reference], download.id == id else { return }
        if isDone { downloads[reference] = nil; return }
        download.waiting -= 1
        if download.waiting <= 0 {
            download.isCancelled = true
            download.task.cancel()
        }
        downloads[reference] = download
    }

    private func fetch(_ reference: BlobReference) async throws -> URL {
        guard let session else { throw SyncError.notSetUp }
        func get(_ number: Int) async throws -> Data {
            let name = reference.objectName(number)
            do { return try await session.ring.sealer.open(session.objects.get(name), name: name) } catch ObjectStoreError.notFound {
                throw SyncError.notUploadedYet(reference)
            }
        }
        var hashes: [Data]?
        if reference.chunks > 1 {
            let list = try await get(0)
            guard list.count == reference.chunks * 32 else { throw SyncError.damaged(reference.objectName(0)) }
            hashes = stride(from: 0, to: list.count, by: 32).map { Data(list.dropFirst($0).prefix(32)) }
            guard BlobReference.hash(hashes ?? []) == reference.hash else { throw SyncError.damaged(reference.objectName(0)) }
        }
        let part = Self.blobFile(folder, reference.fileName + ".part")
        if !FileManager.default.fileExists(atPath: part.path) { try Data().write(to: part) }
        let handle = try FileHandle(forUpdating: part)
        defer { try? handle.close() }
        func matches(_ hash: Data, _ number: Int) -> Bool { hashes.map { $0[number - 1] == hash } ?? (BlobReference.hash([hash]) == reference.hash) }
        // Only checked chunks were written, but after a power cut some may not
        // have reached the disk.
        let written = try await Self.hashesOfPart(part)
        var next = 1
        while next <= min(written.hashes.count, reference.chunks), matches(written.hashes[next - 1], next) { next += 1 }
        if next > reference.chunks, written.size != reference.size { next = reference.chunks }
        try handle.truncate(atOffset: UInt64(min((next - 1) * BlobReference.chunkSize, reference.size)))
        try handle.seekToEnd()
        while next <= reference.chunks {
            try Task.checkCancellation()
            let content = try await get(next)
            let hash = Data(SHA256.hash(data: content))
            guard matches(hash, next),
                  content.count == (next < reference.chunks ? BlobReference.chunkSize : reference.size - (next - 1) * BlobReference.chunkSize) else {
                throw SyncError.damaged(reference.objectName(next))
            }
            try handle.write(contentsOf: content)
            next += 1
        }
        try syncToDisk(part)
        // Nothing may refer to it any more by now.
        guard try main.isReferenced(reference.description) else {
            try? FileManager.default.removeItem(at: part)
            throw SyncError.notUploadedYet(reference)
        }
        let url = file(reference)
        try FileManager.default.moveItem(at: part, to: url)
        return url
    }

    /// The hashes of the chunks in a file that was partly downloaded, worked
    /// out away from the actor.
    private nonisolated static func hashesOfPart(_ file: URL) async throws -> (hashes: [Data], size: Int) {
        let read = try readHashes(file)
        return read.size == 0 ? ([], 0) : read
    }

    // MARK: Collecting

    /// Deletes blobs that nothing refers to on any device.
    func collectBlobs(_ session: Session) async throws {
        for (blob, noted) in try main.droppedBlobs() {
            guard let noted, isSettled(noted, session), let reference = BlobReference(blob), reference != uploading else { continue }
            for name in reference.objectNames { try await session.objects.delete(name) }
            // An edit made meanwhile may refer to it again; then it stays
            // here, if it is here, and goes up again.
            try main.change { _ in
                if try !main.isReferenced(blob) {
                    removeFile(of: reference)
                    try main.forgetDropped(blob)
                } else if localFile(of: reference) != nil {
                    try main.addUpload(blob)
                }
            }
        }
        try await sendRestoredBlobs(session)
        // Blobs that only logs that don't count referred to: those of a removed
        // device past its last one, or of a device whose addition lost.
        let back = state.swept.filter(session.ring.isCurrent)
        if !back.isEmpty { try main.change { $0.swept.subtract(back) } }
        guard now.timeIntervalSince(state.keyringSince ?? now) > Self.leftoverAge else { return }
        for gone in state.everyDevice.subtracting(state.swept).sorted() where !session.ring.isCurrent(gone) {
            guard state.rebuild == nil, try main.unsentIDs().isEmpty, isSettled(state.applied, session) else { return }
            let known = Set(try (main.referencedBlobs() + main.droppedBlobs().map(\.blob)).compactMap { BlobReference($0)?.objectName(0).dropLast() })
            for name in try await session.objects.list("blob/\(gone)/") where !known.contains(name.prefix(through: name.lastIndex(of: "/") ?? name.startIndex)) {
                try await session.objects.delete(name)
            }
            try main.change { $0.swept.insert(gone) }
        }
    }

    /// Sends dropped blobs that something refers to again, if this device has
    /// them and they're gone from the store. Another device may have deleted
    /// them before it knew, so each is watched until all devices know and
    /// it's all there.
    private func sendRestoredBlobs(_ session: Session) async throws {
        for (blob, noted) in try main.restoredBlobs() {
            guard let reference = BlobReference(blob) else { continue }
            // Before the store is asked: what's there then stays there.
            let isLast = noted.map { isSettled($0, session) } ?? false
            var isMissing = false
            if try main.isReferenced(blob), try !main.isUploading(blob), localFile(of: reference) != nil {
                let first = reference.objectName(1)
                let stored = Set(try await session.objects.list(String(first.dropLast())))
                isMissing = !stored.isSuperset(of: reference.objectNames)
            }
            try main.change { _ in
                if isMissing, try main.isReferenced(blob) { try main.addUpload(blob) }
                if isLast, try !main.isUploading(blob) { try main.forgetRestored(blob) }
            }
        }
    }
}

/// Makes sure that a file or folder is on the disk.
func syncToDisk(_ url: URL) throws {
    let descriptor = open(url.path, O_RDONLY)
    guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
    defer { close(descriptor) }
    #if canImport(Darwin)
    // `fsync` alone leaves data in the drive's cache. Not every volume can do
    // more.
    if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
    #endif
    guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
}

/// Runs `body` and releases what Foundation autoreleased in it.
func releasing<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(Darwin)
    try autoreleasepool(invoking: body)
    #else
    try body()
    #endif
}
