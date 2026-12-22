import Automerge
import Crypto
import Foundation

/// Large files (docs/FORMAT.md, "Blobs"). A document refers to a blob; its
/// content goes up and down apart from the logs, so a long video never holds
/// up an edit.
extension SyncEngine {
    static func blobFile(_ folder: URL, _ name: String) -> URL { folder.appendingPathComponent("blobs/" + name) }
    private func file(_ reference: BlobReference) -> URL { Self.blobFile(folder, reference.fileName) }

    /// Deletes files of blobs that nothing here knows, left by a stop.
    static func sweepBlobs(folder: URL, _ replica: Replica) throws {
        let known = Set(try (replica.referencedBlobs() + replica.droppedBlobs().map(\.blob)).compactMap { BlobReference($0)?.fileName })
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("blobs").path)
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
        let writer = await device, random = UUID().uuidString.lowercased()
        let copy = Self.blobFile(folder, "\(writer)-\(random)")
        do {
            try FileManager.default.copyItem(at: source, to: copy)
            let handle = try FileHandle(forReadingFrom: copy)
            defer { try? handle.close() }
            var hashes: [Data] = [], size = 0
            while let chunk = try handle.read(upToCount: BlobReference.chunkSize), !chunk.isEmpty {
                hashes.append(Data(SHA256.hash(data: chunk)))
                size += chunk.count
            }
            if hashes.isEmpty { hashes = [Data(SHA256.hash(data: Data()))] }
            let reference = BlobReference(writer: writer, random: random, size: size, chunkHashes: hashes)
            try await refer(id, name, to: reference)
            return reference
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
    }

    private func refer(_ id: EntityID, _ name: String, to reference: BlobReference) throws {
        try requireEditing()
        try main.change { state in
            try edit(id, &state) { document in
                try document.put(obj: .ROOT, key: BlobReference.fieldPrefix + name, value: .String(reference.description))
            }
            try main.addUpload(reference.description, next: reference.chunks > 1 ? 0 : 1)
        }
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

    /// Frees the space of a blob's content on this device. The store then may
    /// hold the only copy. Returns `false`, and keeps it, while it hasn't all
    /// gone up, or while another device may still delete it from the store.
    @discardableResult
    public func evict(_ reference: BlobReference) throws -> Bool {
        guard state.vault != nil, try !main.isUploading(reference.description), try !main.isRestored(reference.description) else { return false }
        try? FileManager.default.removeItem(at: file(reference))
        return true
    }

    // MARK: Going up and down

    /// Sends the blobs that haven't gone up. Goes on where it stopped, so
    /// cancel it at any time. Returns how many it finished.
    ///
    /// Sync first: a blob whose document isn't in the store yet only takes up
    /// space there.
    @discardableResult
    public func uploadBlobs() async throws -> Int {
        guard uploading == nil else { return 0 }
        defer { uploading = nil }
        var finished = 0
        for (blob, first) in try main.blobUploads() {
            guard let reference = BlobReference(blob) else { continue }
            uploading = reference
            var next = first
            while next <= reference.chunks {
                try Task.checkCancellation()
                // The keyring may change while a chunk goes up.
                guard phase == .on, state.rebuild == nil, state.replacing == nil, let session, session.ring.isCurrent(device) else { return finished }
                guard try main.isReferenced(blob), try main.isUploading(blob) else { break }
                let name = reference.objectName(next)
                let content = try next == 0 ? chunkHashes(reference).reduce(Data(), +) : chunk(next, of: reference)
                do { try await session.objects.create(name, session.ring.sealer.seal(content, name: name)) } catch ObjectStoreError.alreadyExists {
                    // Sent just before the app stopped.
                    guard try await session.ring.sealer.open(session.objects.get(name), name: name) == content else { throw SyncError.replaced(name) }
                }
                next += 1
                try main.change { _ in
                    if next > reference.chunks { try main.finishUpload(blob) } else { try main.addUpload(blob, next: next) }
                }
                if next > reference.chunks { finished += 1 }
            }
        }
        return finished
    }

    private func chunk(_ number: Int, of reference: BlobReference) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file(reference))
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64((number - 1) * BlobReference.chunkSize))
        return try handle.read(upToCount: BlobReference.chunkSize) ?? Data()
    }

    private func chunkHashes(_ reference: BlobReference) throws -> [Data] {
        try (1...reference.chunks).map { Data(SHA256.hash(data: try chunk($0, of: reference))) }
    }

    /// The blob's content, fetched from the store if it isn't here, and
    /// checked against the reference. Goes on where it stopped.
    ///
    /// Throws ``SyncError/notUploadedYet(_:)`` while the device that added it
    /// hasn't sent all of it.
    public func download(_ reference: BlobReference) async throws -> URL {
        if let local = localFile(of: reference) { return local }
        if let running = downloads[reference] { return try await running.value }
        let task = Task { try await fetch(reference) }
        downloads[reference] = task
        defer { downloads[reference] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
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
        // Only checked chunks are written, but a power cut may have damaged
        // them or cut them short. So what's there is checked again.
        var next = 1
        while let hashes, next <= reference.chunks, let chunk = try handle.read(upToCount: BlobReference.chunkSize),
              Data(SHA256.hash(data: chunk)) == hashes[next - 1] {
            try Task.checkCancellation()
            next += 1
        }
        try handle.truncate(atOffset: UInt64(min((next - 1) * BlobReference.chunkSize, reference.size)))
        while next <= reference.chunks {
            try Task.checkCancellation()
            let content = try await get(next)
            let hash = Data(SHA256.hash(data: content))
            guard hashes.map({ $0[next - 1] == hash }) ?? (BlobReference.hash([hash]) == reference.hash),
                  content.count == (next < reference.chunks ? BlobReference.chunkSize : reference.size - (next - 1) * BlobReference.chunkSize) else {
                throw SyncError.damaged(reference.objectName(next))
            }
            try handle.write(contentsOf: content)
            next += 1
        }
        try handle.synchronize()
        // Nothing may refer to it any more by now.
        guard try main.isReferenced(reference.description) else {
            try? FileManager.default.removeItem(at: part)
            throw SyncError.notUploadedYet(reference)
        }
        let url = file(reference)
        try FileManager.default.moveItem(at: part, to: url)
        return url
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
                    try? FileManager.default.removeItem(at: file(reference))
                    try? FileManager.default.removeItem(at: Self.blobFile(folder, reference.fileName + ".part"))
                    try main.forgetDropped(blob)
                } else if localFile(of: reference) != nil {
                    try main.addUpload(blob, next: reference.chunks > 1 ? 0 : 1)
                }
            }
        }
        try await sendRestoredBlobs(session)
        // Blobs that only logs that don't count referred to: those of a removed
        // device past its last one, or of a device whose addition lost.
        let back = state.swept.filter(session.ring.isCurrent)
        if !back.isEmpty { try main.change { $0.swept.subtract(back) } }
        guard now.timeIntervalSince(session.ring.payload.createdAt) > Self.leftoverAge else { return }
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
                if isMissing, try main.isReferenced(blob) { try main.addUpload(blob, next: reference.chunks > 1 ? 0 : 1) }
                if isLast, try !main.isUploading(blob) { try main.forgetRestored(blob) }
            }
        }
    }
}
