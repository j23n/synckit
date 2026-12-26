import Automerge
import Crypto
import Foundation

/// Large files (docs/FORMAT.md, "Blobs"). A document refers to a blob; its
/// content goes up and down apart from the logs, so a long video never holds
/// up an edit.
extension SyncEngine {
    static func blobFile(_ folder: URL, _ name: String) -> URL { folder.appendingPathComponent("blobs/" + name) }
    /// The blob's file, or the part of it that has come down.
    nonisolated func file(_ reference: BlobReference, isPart: Bool = false) -> BlobFile {
        BlobFile(url: Self.blobFile(folder, reference.fileName + (isPart ? ".part" : "")), key: main.key.blob(reference.keyName))
    }

    func removeFile(of reference: BlobReference) {
        for isPart in [false, true] { try? FileManager.default.removeItem(at: file(reference, isPart: isPart).url) }
    }

    /// Deletes files of blobs that nothing here knows, left by a stop.
    /// `attaching` are those that nothing refers to yet.
    /// What it can't delete now goes another time.
    static func sweepBlobs(folder: URL, _ replica: Replica, besides attaching: Set<String>) {
        guard let blobs = try? replica.knownBlobs() else { return }
        for name in leftovers(among: files(in: folder), blobs, besides: attaching) { try? FileManager.default.removeItem(at: blobFile(folder, name)) }
    }

    private static func files(in folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("blobs").path)) ?? []
    }

    private static func leftovers(among files: [String], _ blobs: [String], besides attaching: Set<String> = []) -> [String] {
        let known = Set(blobs.compactMap { BlobReference($0)?.fileName }).union(attaching)
        return files.filter { !known.contains($0.hasSuffix(".part") ? String($0.dropLast(5)) : $0) }
    }

    /// The same after the start, beside everything else, because it takes a
    /// second or more with many blobs. There are seldom any leftovers. If there
    /// may be, it looks again while nothing can be attached.
    nonisolated func sweepBlobsAside() async {
        let files = Self.files(in: folder)
        guard !files.isEmpty, let blobs = try? await knownBlobs(), !Self.leftovers(among: files, blobs).isEmpty else { return }
        await sweepBlobs()
    }

    private func knownBlobs() throws -> [String] { try main.knownBlobs() }
    private func sweepBlobs() { Self.sweepBlobs(folder: folder, main, besides: attaching) }

    // MARK: Adding and finding

    /// Copies a file into SyncKit's folder, encrypted, and makes the entity's field
    /// `blob.<name>` refer to it, in place of what it referred to. Call
    /// ``uploadBlobs()`` to send it.
    @discardableResult
    public nonisolated func attach(_ source: URL, to id: EntityID, as name: String) async throws -> BlobReference {
        try await attach(to: id, as: name) { try $0.write(contentsOf: source) }
    }

    /// The same for content in memory, which so never gets to the disk without
    /// encryption.
    @discardableResult
    public nonisolated func attach(_ content: Data, to id: EntityID, as name: String) async throws -> BlobReference {
        try await attach(to: id, as: name) { try $0.write(content) }
    }

    private nonisolated func attach(to id: EntityID, as name: String, _ write: (BlobFile) throws -> (hashes: [Data], size: Int)) async throws -> BlobReference {
        let random = UUID().uuidString.lowercased(), writer = await beginAttaching(random), keyName = BlobReference.keyName(writer, random)
        let copy = BlobFile(url: Self.blobFile(folder, keyName), key: main.key.blob(keyName))
        do {
            let (hashes, size) = try write(copy)
            let reference = BlobReference(writer: writer, random: random, size: size, chunkHashes: hashes)
            try await refer(id, name, to: reference, in: copy.url, hashes: hashes.reduce(Data(), +))
            return reference
        } catch {
            await stopAttaching(keyName, copy.url)
            throw error
        }
    }

    private func beginAttaching(_ random: String) -> String {
        attaching.insert(BlobReference.keyName(device, random))
        return device
    }

    private func stopAttaching(_ keyName: String, _ copy: URL) {
        attaching.remove(keyName)
        try? FileManager.default.removeItem(at: copy)
    }

    private func refer(_ id: EntityID, _ name: String, to reference: BlobReference, in copy: URL, hashes: Data) throws {
        try requireEditing()
        let url = file(reference).url
        try FileManager.default.moveItem(at: copy, to: url)
        do {
            // The database survives a power cut, so its files must too.
            try syncToDisk(url.deletingLastPathComponent())
            try main.change { state in
                try edit(id, &state) { document in
                    try document.put(obj: .ROOT, key: BlobReference.fieldPrefix + name, value: .String(reference.description))
                }
                try main.addUpload(reference.description, hashes: hashes)
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        attaching.remove(reference.keyName)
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

    /// Whether the blob's content is on this device.
    public nonisolated func isOnDevice(_ reference: BlobReference) -> Bool {
        FileManager.default.fileExists(atPath: Self.blobFile(folder, reference.fileName).path)
    }

    /// The blob's content on this device, or the part of it in `range`, such
    /// as what a video player asks for. Throws
    /// ``SyncError/notDownloaded(_:)`` when it isn't here, and
    /// ``SyncError/contentLost(_:)`` when the file is damaged.
    public nonisolated func read(_ reference: BlobReference, in range: Range<Int>? = nil) async throws -> Data {
        let range = (range ?? 0..<reference.size).clamped(to: 0..<reference.size)
        var result = Data(capacity: range.count)
        try eachChunk(of: reference, in: range) { result += $0 }
        return result
    }

    /// Writes the blob's content to a new file that others can read, such as
    /// one to share. It isn't encrypted, so delete it soon. Throws as
    /// ``read(_:in:)`` does.
    public nonisolated func export(_ reference: BlobReference, to url: URL) async throws {
        guard isOnDevice(reference) else { throw SyncError.notDownloaded(reference) }
        try Data().write(to: url, options: .withoutOverwriting)
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try eachChunk(of: reference, in: 0..<reference.size) { try handle.write(contentsOf: $0) }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Passes the content in `range` to `body`, a chunk or less at a time.
    private nonisolated func eachChunk(of reference: BlobReference, in range: Range<Int>, _ body: (Data) throws -> Void) throws {
        guard isOnDevice(reference) else { throw SyncError.notDownloaded(reference) }
        let file = file(reference), handle = try FileHandle(forReadingFrom: file.url), size = BlobReference.chunkSize
        defer { try? handle.close() }
        for number in stride(from: range.lowerBound / size + 1, through: (range.upperBound + size - 1) / size, by: 1) where !range.isEmpty {
            try Task.checkCancellation()
            try releasing {
                let start = (number - 1) * size
                guard let content = file.chunk(number, from: handle), content.count == min(size, reference.size - start) else {
                    throw SyncError.contentLost(reference)
                }
                let part = range.clamped(to: start..<start + content.count)
                try body(content.dropFirst(part.lowerBound - start).prefix(part.count))
            }
        }
    }

    /// The blobs that some entity refers to and that aren't on this device.
    public func blobsElsewhere() throws -> [BlobReference] {
        try main.referencedBlobs().compactMap { BlobReference($0) }.filter { !isOnDevice($0) }
    }

    /// The ones of these blobs that the store has whole. Fetch only those while
    /// another device still uploads: this asks the store once, and
    /// ``download(_:)`` would ask it for each. The store may show one late, so
    /// look again after the next sync.
    public func blobsInStore(_ references: [BlobReference]) async throws -> Set<BlobReference> {
        guard let session else { throw SyncError.notSetUp }
        let result = try await Self.listed(references, in: session.objects)
        // After a day this device asks the others for the rest.
        let lacking = try references.filter { try !result.contains($0) && state.lacking[$0.description] == nil && !isOnDevice($0) && main.isReferenced($0.description) }
        if !lacking.isEmpty { try main.change { state in for reference in lacking { state.lacking[reference.description] = now } } }
        return result
    }

    /// Away from the actor, because there may be 100,000.
    @concurrent
    private nonisolated static func listed(_ references: [BlobReference], in objects: any ObjectStore) async throws -> Set<BlobReference> {
        let stored = Set(try await objects.list("blob/"))
        return Set(references.filter { stored.isSuperset(of: $0.objectNames) })
    }

    /// The blobs that haven't all gone up.
    @concurrent
    public nonisolated func blobsToUpload() async throws -> [BlobReference] {
        // Beside the engine: the first upload of a large library has 100,000.
        try await blobUploads().compactMap { BlobReference($0) }
    }

    private func blobUploads() throws -> [String] { try main.blobUploads() }

    /// Frees the space of a blob's content on this device. The store then may
    /// hold the only copy. Returns `false`, and keeps it, until all of it has
    /// gone up and another device, if there is one, has read what refers to
    /// it: until then nobody else would keep it in the store. Nor while another
    /// device may still delete it from there, or the store can't confirm that
    /// it's up (``ObjectStore/isConfirmed(_:)``).
    @discardableResult
    public func evict(_ reference: BlobReference) async throws -> Bool {
        guard try mayEvict(reference), let session else { return false }
        guard Set(try await session.objects.list(reference.objectPrefix)).isSuperset(of: reference.objectNames) else {
            try await sendAgain(reference, session)
            return false
        }
        for name in reference.objectNames { guard try await session.objects.isConfirmed(name) else { return false } }
        if try main.isUnchecked(reference.description) {
            guard try await damagedObjects(of: reference, session).isEmpty else {
                // Goes up again.
                try await sendAgain(reference, session)
                return false
            }
            try main.change { _ in try main.setUnchecked(reference.description, false) }
        }
        // Much may have changed meanwhile.
        guard try mayEvict(reference) else { return false }
        try? FileManager.default.removeItem(at: file(reference).url)
        return true
    }

    private func mayEvict(_ reference: BlobReference) throws -> Bool {
        let blob = reference.description
        guard phase == .on, !state.isLeftOut, !state.isDisputed, !state.isHolding, state.rebuild == nil, state.replacing == nil,
              let session, session.ring.isCurrent(device),
              try main.upload(blob) == nil, try !main.isRestored(blob), let log = try main.lastLog(referringTo: blob) else { return false }
        let others = session.ring.devices.map(\.id).filter { $0 != device }
        guard log == 0 || others.isEmpty || others.contains(where: { other in
            guard let marker = state.seen[other]?.body else { return false }
            return marker.keyring == session.ring.id && marker.applied[device] ?? 0 >= log
        }) else { return false }
        return true
    }

    /// The objects of a blob that the store lacks, that don't hold what the
    /// reference says, or that others may have no key for. Reads all of them.
    private func damagedObjects(of reference: BlobReference, _ session: Session) async throws -> [String] {
        func content(_ number: Int) async throws -> Data? {
            let name = reference.objectName(number)
            do {
                let object = try await session.objects.get(name)
                guard let key = Sealer.keyID(of: object), session.ring.shared.contains(key) else { return nil }
                return try session.ring.sealer.open(object, name: name)
            } catch is SyncError { return nil } catch ObjectStoreError.notFound { return nil }
        }
        var result: [String] = [], hashes: Data?
        if reference.chunks > 1 {
            let list = try await content(0) ?? Data(), parts = stride(from: 0, to: list.count, by: 32).map { Data(list.dropFirst($0).prefix(32)) }
            if parts.count == reference.chunks, BlobReference.hash(parts) == reference.hash { hashes = list } else {
                result.append(reference.objectName(0))
                hashes = try main.upload(reference.description)?.hashes
                if hashes == nil, isOnDevice(reference) { hashes = try await Self.hashes(of: reference, in: file(reference)) }
            }
        }
        for number in 1...reference.chunks {
            try Task.checkCancellation()
            let hash = try await content(number).map { Data(SHA256.hash(data: $0)) }
            let isRight = reference.chunks == 1 ? hash.map { BlobReference.hash([$0]) == reference.hash } == true
                : hash != nil && hash == hashes?.dropFirst((number - 1) * 32).prefix(32)
            if !isRight { result.append(reference.objectName(number)) }
        }
        return result
    }

    /// Deletes what is damaged in the store and puts the blob in line again.
    private func sendAgain(_ reference: BlobReference, _ session: Session) async throws {
        guard isOnDevice(reference) else { return }
        let damaged = try await damagedObjects(of: reference, session)
        guard !damaged.isEmpty, isOnDevice(reference), try main.isReferenced(reference.description) else { return }
        // In line first, so that the file stays meanwhile, and again
        // afterwards, because an upload may have found the old ones.
        try main.change { _ in try main.addUpload(reference.description) }
        for name in damaged { try await session.objects.delete(name) }
        try main.change { _ in if try main.isReferenced(reference.description) { try main.addUpload(reference.description) } }
    }

    /// Sends blobs again that another device couldn't fetch, if they're here.
    func sendMissingBlobs(_ session: Session) async throws {
        guard !state.isHolding else { return }
        for (reader, record) in state.seen.sorted(by: { $0.key < $1.key }) where session.ring.isCurrent(reader) && state.resent[reader] != record.number {
            for reference in (record.body.missingBlobs ?? []).compactMap({ BlobReference($0) }) where isOnDevice(reference) {
                guard try main.isReferenced(reference.description), try !main.isUploading(reference.description) else { continue }
                // Its own file may be damaged too, and the store may not hand
                // over all of it. The reader says so again if it goes on.
                do { try await sendAgain(reference, session) } catch SyncError.contentLost {} catch ObjectStoreError.unavailable {}
            }
            try main.change { $0.resent[reader] = record.number }
        }
    }

    /// Now and then, puts the blobs in line again that are on this device and
    /// that the store lost, such as when the person deleted the app's data
    /// there. Only once some have been missing for a day, because the store
    /// may be late. Nobody else may ever ask for them.
    func checkBlobs(_ session: Session) async throws {
        let isMissing = state.blobsMissingSince != nil, last = state.blobsMissingSince ?? state.blobsCheckedAt ?? .distantPast
        guard now.timeIntervalSince(last) > (isMissing ? Self.patience : Self.blobsCheckedEvery) else { return }
        let stored = Set(try await session.objects.list("blob/"))
        let missing = try main.referencedBlobs().compactMap { BlobReference($0) }.filter { reference in
            try isOnDevice(reference) && !main.isUploading(reference.description) && !stored.isSuperset(of: reference.objectNames)
        }
        try main.change { state in
            state.blobsMissingSince = missing.isEmpty || isMissing ? nil : now
            state.blobsCheckedAt = now
            if isMissing { for reference in missing { try main.addUpload(reference.description) } }
        }
    }

    // MARK: Going up and down

    /// Sends the blobs that haven't gone up, the small ones first, so that
    /// thumbnails don't wait behind videos. Many small ones go up in one
    /// request, where the store can do that. Goes on where it stopped, so cancel
    /// it at any time. Takes in blobs that are added meanwhile. Returns how many
    /// it finished.
    ///
    /// Sync first: a blob begins to go up only once the edit that refers to it
    /// is in the store. Should this device go back to a backup without that
    /// edit, nobody else would ever delete the blob. A sync can run meanwhile.
    /// When the content of some is gone or was changed, the others still go up,
    /// and then it throws ``SyncError/contentLost(_:)``.
    ///
    /// - Parameter atOnce: how many requests go up side by side. A store far
    ///   away answers slowly, so one after the other would take days for many
    ///   small blobs.
    @discardableResult
    public func uploadBlobs(atOnce: Int = 4) async throws -> Int {
        guard !isUploading else { return 0 }
        isUploading = true
        defer { isUploading = false }
        return try await withThrowingTaskGroup(of: Sent.self) { group in
            var line = try await uploadLine(), readAt = ContinuousClock.now
            var finished = 0, lost: SyncError?, givenUp: Set<BlobReference> = [], running = 0
            // Some may be in the store already, from before this device started
            // over. Each of those is looked at by itself.
            let limit = line.isEmpty ? .one : try await uploadLimit(), known = limit.count > 1 ? try await prefixesInStore() : []
            while true {
                while running < max(1, atOnce) {
                    var load: [BlobReference] = [], bytes = 0
                    while let next = line.last {
                        let isAlone = limit.count <= 1 || next.chunks > 1 || known.contains(next.objectPrefix)
                        guard load.isEmpty || !isAlone && load.count < limit.count && bytes + next.size <= limit.bytes else { break }
                        line.removeLast()
                        guard !uploading.contains(next), !givenUp.contains(next) else { continue }
                        uploading.insert(next)
                        load.append(next)
                        bytes += next.size
                        if isAlone { break }
                    }
                    guard !load.isEmpty else { break }
                    running += 1
                    group.addTask { [load] in try await self.uploadLoad(load) }
                }
                guard let sent = try await group.next() else { break }
                running -= 1
                finished += sent.finished
                for case .contentLost(let reference) in sent.lost {
                    givenUp.insert(reference)
                    lost = lost ?? .contentLost(reference)
                }
                // A long upload is no reason for new ones to wait.
                if readAt.duration(to: .now) > .seconds(10) { (line, readAt) = (try await uploadLine(), .now) }
            }
            if let lost { throw lost }
            return finished
        }
    }

    /// The blobs to upload, the next one last.
    @concurrent
    private nonisolated func uploadLine() async throws -> [BlobReference] {
        try await blobsToUpload().enumerated().sorted { ($0.element.size, $0.offset) > ($1.element.size, $1.offset) }.map(\.element)
    }

    /// What became of blobs that were to go up.
    private struct Sent: Sendable {
        var finished = 0
        var lost: [SyncError] = []
    }

    private func uploadLimit() async throws -> BatchLimit { try await uploadSession?.objects.batchLimit() ?? .one }

    /// The prefixes of the blobs of which the store has something.
    @concurrent
    private nonisolated func prefixesInStore() async throws -> Set<String> {
        guard let objects = await uploadSession?.objects else { return [] }
        return Set(try await objects.list("blob/").map { String($0.prefix(through: $0.lastIndex(of: "/") ?? $0.startIndex)) })
    }

    private func uploadLoad(_ references: [BlobReference]) async throws -> Sent {
        defer { uploading.subtract(references) }
        var sent = Sent(), left = references
        if references.count > 1 { (sent.finished, left) = try await uploadTogether(references) }
        for reference in left {
            do { if try await upload(reference) { sent.finished += 1 } } catch SyncError.contentLost {
                // All of it may be in the store already.
                if let session, try await damagedObjects(of: reference, session).isEmpty {
                    try main.change { _ in try main.finishUpload(reference.description) }
                } else { sent.lost.append(.contentLost(reference)) }
            }
        }
        return sent
    }

    /// Sends blobs of one chunk each in one go. Returns how many are in the
    /// store now, and those to look at one by one: their content is gone from
    /// here, or the store has something under their name.
    private func uploadTogether(_ references: [BlobReference]) async throws -> (finished: Int, left: [BlobReference]) {
        let vault = state.vault
        var contents: [(reference: BlobReference, hashes: Data, content: Data)] = [], left: [BlobReference] = []
        for reference in references {
            try Task.checkCancellation()
            do {
                var hashes = try main.upload(reference.description)?.hashes ?? Data()
                if hashes.count != 32 { hashes = try await Self.hashes(of: reference, in: file(reference)) }
                contents.append((reference, hashes, try await Self.chunk(1, of: reference, in: file(reference), hashes)))
            } catch SyncError.contentLost { left.append(reference) }
        }
        // From here to the store without a pause, so nothing changes meanwhile.
        guard let session = uploadSession, state.vault == vault else { return (0, left) }
        let isAllOut = try main.nextOutgoing() == nil
        contents = try contents.filter { reference, _, _ in
            let blob = reference.description
            guard try main.isReferenced(blob), let next = try main.upload(blob)?.next else { return false }
            return try next == 1 || next < 0 && isAllOut && main.lastLog(referringTo: blob) != nil
        }
        guard !contents.isEmpty else { return (0, left) }
        try main.change { _ in
            for (reference, hashes, _) in contents {
                try main.setUpload(reference.description, next: 1, hashes: hashes)
                try main.setUnchecked(reference.description, false)
            }
        }
        let objects = try contents.map { reference, _, content in
            let name = reference.objectName(1)
            return NewObject(name, try session.ring.sealer.seal(content, name: name))
        }
        let sending = contents.map(\.reference)
        contents = []
        let results = await session.objects.create(objects)
        guard state.vault == vault else { return (0, left) }
        var finished = 0, failure: (any Error)?
        try main.change { _ in
            for (reference, result) in zip(sending, results) {
                let blob = reference.description
                switch result {
                case .success:
                    guard try main.isReferenced(blob), try main.upload(blob)?.next == 1 else { continue }
                    try main.finishUpload(blob)
                    finished += 1
                case .failure(ObjectStoreError.alreadyExists): left.append(reference)
                case .failure(let error): failure = failure ?? error
                }
            }
        }
        if let failure { throw failure }
        return (finished, left)
    }

    /// The vault to upload to, while this device may.
    private var uploadSession: Session? {
        guard phase == .on, !state.isLeftOut, !state.isHolding, state.rebuild == nil, state.replacing == nil, let session, session.ring.isCurrent(device) else { return nil }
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
            guard let session = uploadSession, try main.nextOutgoing() == nil, try main.lastLog(referringTo: blob) != nil else { return false }
            // All of it may be there already, from before this device started
            // over or was added again.
            inStore = Set(try await session.objects.list(reference.objectPrefix))
            guard try next() == expected else { return false }
            expected = reference.chunks > 1 ? 0 : 1
            try main.change { _ in
                try main.setUpload(blob, next: expected, hashes: hashes)
                // To read them all would be as much work as sending them.
                try main.setUnchecked(blob, !inStore.isEmpty)
            }
        }
        let limit = try await uploadLimit()
        while true {
            try Task.checkCancellation()
            // As many chunks as the store takes at once.
            var numbers: [Int] = [], contents: [Data] = [], bytes = 0, end = expected
            while end <= reference.chunks {
                if !inStore.contains(reference.objectName(end)) {
                    guard numbers.isEmpty || numbers.count < limit.count && bytes + reference.objectSize(end) <= limit.bytes else { break }
                    numbers.append(end)
                    contents.append(try await end == 0 ? hashes : Self.chunk(end, of: reference, in: file(reference), hashes))
                    bytes += reference.objectSize(end)
                }
                end += 1
            }
            guard let session = uploadSession, try next() == expected else { return false }
            var failure: (any Error)?
            if !numbers.isEmpty {
                let objects = try zip(numbers, contents).map { number, content in
                    let name = reference.objectName(number)
                    return NewObject(name, try session.ring.sealer.seal(content, name: name))
                }
                let results = await session.objects.create(objects)
                for (index, result) in results.enumerated() {
                    do {
                        do { try result.get() } catch ObjectStoreError.alreadyExists { try await replace(objects[index], unlessItHolds: contents[index], session) }
                    } catch {
                        // It goes on from here the next time.
                        (failure, end) = (error, numbers[index])
                        break
                    }
                }
            }
            guard try next() == expected else {
                if let failure { throw failure }
                return false
            }
            expected = end
            try main.change { _ in
                if expected > reference.chunks { try main.finishUpload(blob) } else { try main.setUpload(blob, next: expected, hashes: hashes) }
            }
            if let failure { throw failure }
            if expected > reference.chunks { return true }
        }
    }

    /// For a name that the store already has. It was sent just before the app
    /// stopped, unless someone else put something there.
    private func replace(_ object: NewObject, unlessItHolds content: Data, _ session: Session) async throws {
        do { if try await session.ring.sealer.open(session.objects.get(object.name), name: object.name) == content { return } } catch is SyncError {} catch ObjectStoreError.notFound {}
        try await session.objects.delete(object.name)
        try await session.objects.create(object.name, object.data)
    }

    /// Reads a chunk, away from the actor, and checks that it's what the
    /// reference says.
    private nonisolated static func chunk(_ number: Int, of reference: BlobReference, in file: BlobFile, _ hashes: Data) async throws -> Data {
        let handle = try? FileHandle(forReadingFrom: file.url)
        defer { try? handle?.close() }
        guard let handle, let content = file.chunk(number, from: handle), Data(SHA256.hash(data: content)) == hashes.dropFirst((number - 1) * 32).prefix(32) else { throw SyncError.contentLost(reference) }
        return content
    }

    private nonisolated static func hashes(of reference: BlobReference, in file: BlobFile) async throws -> Data {
        guard let hashes = try? file.hashes(upTo: reference.chunks), BlobReference.hash(hashes) == reference.hash else { throw SyncError.contentLost(reference) }
        return hashes.reduce(Data(), +)
    }

    /// Fetches the blob's content from the store if it isn't here, and checks
    /// it against the reference. ``read(_:in:)`` then has it. Goes on where it
    /// stopped. Two calls for one blob share the work, which stops when both
    /// are cancelled.
    ///
    /// Throws ``SyncError/notUploadedYet(_:)`` while the device that added it
    /// hasn't sent all of it.
    public func download(_ reference: BlobReference) async throws {
        while let old = downloads[reference], old.isCancelled {
            _ = try? await old.task.value
            if downloads[reference]?.id == old.id { downloads[reference] = nil }
        }
        if isOnDevice(reference) { return }
        let download = downloads[reference] ?? Download(task: Task { try await fetch(reference) })
        downloads[reference, default: download].waiting += 1
        defer { leave(reference, download.id, isDone: true) }
        try await withTaskCancellationHandler { try await download.task.value } onCancel: { Task { await leave(reference, download.id, isDone: false) } }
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

    private func fetch(_ reference: BlobReference) async throws {
        let blob = reference.description
        do { try await fetchAll(reference) } catch {
            // After a day this device asks the others for it.
            var isLacking = false
            switch error {
            case SyncError.notUploadedYet, SyncError.damaged, SyncError.untrusted, SyncError.unknownKeyring: isLacking = try main.isReferenced(blob)
            default: break
            }
            if isLacking, state.lacking[blob] == nil { try main.change { $0.lacking[blob] = now } }
            throw error
        }
        // It stays in `lacking` until a later marker. The list is saved as a
        // whole, which is slow after each of 10,000 thumbnails.
    }

    private func fetchAll(_ reference: BlobReference) async throws {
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
        let part = file(reference, isPart: true)
        if !FileManager.default.fileExists(atPath: part.url.path) { try Data().write(to: part.url) }
        let handle = try FileHandle(forUpdating: part.url)
        defer { try? handle.close() }
        func matches(_ hash: Data, _ number: Int) -> Bool { hashes.map { $0[number - 1] == hash } ?? (BlobReference.hash([hash]) == reference.hash) }
        // Only checked chunks were written, but after a power cut some may not
        // have reached the disk.
        let written = try await Self.hashesOfPart(part, chunks: reference.chunks)
        var next = 1
        while next <= min(written.count, reference.chunks), matches(written[next - 1], next) { next += 1 }
        if next <= reference.chunks { try handle.truncate(atOffset: BlobFile.offset(of: next)) }
        while next <= reference.chunks {
            try Task.checkCancellation()
            let content = try await get(next)
            let hash = Data(SHA256.hash(data: content))
            guard matches(hash, next),
                  content.count == (next < reference.chunks ? BlobReference.chunkSize : reference.size - (next - 1) * BlobReference.chunkSize) else {
                throw SyncError.damaged(reference.objectName(next))
            }
            try handle.write(contentsOf: part.seal(content, number: next))
            next += 1
        }
        try syncToDisk(part.url)
        // Nothing may refer to it any more by now.
        guard try main.isReferenced(reference.description) else {
            try? FileManager.default.removeItem(at: part.url)
            throw SyncError.notUploadedYet(reference)
        }
        try FileManager.default.moveItem(at: part.url, to: file(reference).url)
    }

    /// The hashes of the chunks in a file that was partly downloaded, worked
    /// out away from the actor.
    private nonisolated static func hashesOfPart(_ file: BlobFile, chunks: Int) async throws -> [Data] {
        try file.hashes(upTo: chunks)
    }

    // MARK: Collecting

    /// How many chunks that the store doesn't list one sync deletes.
    private static let mostUnlisted = 64

    /// Deletes blobs that nothing refers to on any device.
    func collectBlobs(_ session: Session) async throws {
        var stored: [String: [String]]?, guesses = 0
        for (blob, noted) in try main.droppedBlobs() {
            // An edit made since may refer to it again.
            guard let noted, isSettled(noted, session), let reference = BlobReference(blob), !uploading.contains(reference), try !main.isReferenced(blob) else { continue }
            // The store may list a chunk late, so a few that it doesn't list
            // are deleted too. A made-up reference may name 262,144 of them.
            if stored == nil {
                stored = Dictionary(grouping: try await session.objects.list("blob/")) { String($0.prefix(through: $0.lastIndex(of: "/") ?? $0.startIndex)) }
            }
            var names = Set(stored?[reference.objectPrefix] ?? [])
            if reference.chunks <= Self.mostUnlisted {
                let unlisted = Set(reference.objectNames).subtracting(names)
                // The rest with the next sync. One blob always fits, and the
                // space here needn't wait: the deletion is settled.
                guard guesses == 0 || guesses + unlisted.count <= Self.mostUnlisted else {
                    removeFile(of: reference)
                    continue
                }
                guesses += unlisted.count
                names.formUnion(unlisted)
            }
            for name in names.sorted() { try await session.objects.delete(name) }
            // An edit made meanwhile may refer to it again; then it stays
            // here, if it is here, and goes up again.
            try main.change { state in
                if try !main.isReferenced(blob) {
                    state.lacking[blob] = nil
                    removeFile(of: reference)
                    try main.forgetDropped(blob)
                } else if isOnDevice(reference) {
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
            let known = Set(try (main.referencedBlobs() + main.droppedBlobs().map(\.blob)).compactMap { BlobReference($0)?.objectPrefix })
            for name in try await session.objects.list("blob/\(gone)/") where !known.contains(String(name.prefix(through: name.lastIndex(of: "/") ?? name.startIndex))) {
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
            if try main.isReferenced(blob), try !main.isUploading(blob), isOnDevice(reference) {
                let stored = Set(try await session.objects.list(reference.objectPrefix))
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
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(descriptor) }
    #if canImport(Darwin)
    // `fsync` alone leaves data in the drive's cache. Not every volume can do
    // more.
    if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
    #endif
    guard fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Runs `body` and releases what Foundation autoreleased in it.
func releasing<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(Darwin)
    try autoreleasepool(invoking: body)
    #else
    try body()
    #endif
}
