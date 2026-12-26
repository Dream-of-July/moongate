import Foundation

public enum LibraryStoreError: LocalizedError, Sendable, Equatable {
    case unsupportedSchemaVersion(Int)
    case corruptBackupFailed(String)
    case missingLibraryItem(UUID)
    case missingLibraryVersion(UUID)
    case upgradeBackupFailed(String)
    case unreadableBackup

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "This library was created by a newer version of Moongate (schema \(version))."
        case .corruptBackupFailed(let reason):
            return "Moongate could not back up the corrupt library file: \(reason)"
        case .missingLibraryItem:
            return "The selected video is no longer in the library."
        case .missingLibraryVersion:
            return "The selected output version is no longer in the library."
        case .upgradeBackupFailed(let reason):
            return "Moongate could not back up the library before updating it: \(reason)"
        case .unreadableBackup:
            return "This library backup cannot be read."
        }
    }
}

public struct LibraryRecoveredCandidate: Sendable, Equatable, Identifiable {
    public var id: String { LibraryDocument.locationKey(rootPath: rootPath, relativePath: relativePath) }
    public let title: String
    public let relativePath: String
    public let size: Int64?
    public let modifiedAt: Date?
    /// The folder `relativePath` is in when it is not the default downloads
    /// folder (see `LibraryVersion.rootPath`); nil for the default one.
    public let rootPath: String?

    public init(title: String, relativePath: String, size: Int64?, modifiedAt: Date?, rootPath: String? = nil) {
        self.title = title
        self.relativePath = relativePath
        self.size = size
        self.modifiedAt = modifiedAt
        self.rootPath = rootPath
    }
}

/// A copy of the library found next to the live file.
public struct LibraryBackup: Sendable, Equatable, Identifiable {
    public enum Readability: Sendable, Equatable {
        case readable
        case damaged
        case newerVersion
    }

    public var id: URL { url }
    public let url: URL
    public let date: Date
    /// Videos that can be restored. Zero unless the backup is readable.
    public let itemCount: Int
    /// Videos in the backup that this version cannot read and will not restore.
    public let unreadableItemCount: Int
    public let readability: Readability

    public init(
        url: URL,
        date: Date,
        itemCount: Int,
        unreadableItemCount: Int = 0,
        readability: Readability
    ) {
        self.url = url
        self.date = date
        self.itemCount = itemCount
        self.unreadableItemCount = unreadableItemCount
        self.readability = readability
    }
}

/// The serial owner of `Application Support/月之门/library.json`. The actor
/// keeps concurrent queue callbacks from racing one another, while writes use
/// a same-directory temporary file and replacement so an interrupted write
/// cannot silently destroy the previous library.
///
/// Every write merges into the JSON on disk (see `LibraryDocument`), so fields
/// and records from another version of the app survive. A file with a newer
/// schema is never written.
public actor LibraryStore {
    public typealias DataWriter = @Sendable (_ data: Data, _ destination: URL) throws -> Void

    public nonisolated let fileURL: URL
    private let directory: URL
    private let injectedDataWriter: DataWriter?
    /// Raw records that left the library or wait to enter it. Undo and restore
    /// use them to bring back fields the model does not hold.
    private var carriedRecords: [UUID: LibraryDocument.Object] = [:]
    private var carriedItemTags: [UUID: [LibraryTag]] = [:]

    /// Videos in the file that this version cannot read, as of the last read
    /// or write.
    public private(set) var unreadableItemCount = 0
    /// Where a damaged library file was moved by this store, if it was.
    public private(set) var damagedFileURL: URL?

    public init(
        directory: URL = LibraryStore.defaultDirectory,
        fileName: String = "library.json",
        dataWriter: DataWriter? = nil
    ) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(fileName)
        self.injectedDataWriter = dataWriter
    }

    public nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("月之门", isDirectory: true)
    }

    /// A damaged file is moved aside and an empty library is returned;
    /// `damagedFileURL` then says where the original is.
    public func load() throws -> LibraryEnvelope {
        let document = try readDocument()
        var envelope = document.envelope
        let migratedContent = try migrate(&envelope)
        // A version number alone is no reason to rewrite the file. It advances
        // with the first real change.
        if migratedContent {
            try save(envelope)
        }
        return envelope
    }

    public func save(_ envelope: LibraryEnvelope) throws {
        _ = try persist(envelope)
    }

    private func persist(_ envelope: LibraryEnvelope) throws -> LibraryEnvelope {
        let document = try readDocument()
        var persisted = envelope
        persisted.schemaVersion = LibraryEnvelope.currentSchemaVersion
        let usedNames = Set(persisted.items.flatMap(\.tags))
        let removedNames = Set(document.envelope.items.flatMap(\.tags)).subtracting(usedNames)
        if !removedNames.isEmpty {
            let readableIDs = Set(document.envelope.items.map(\.id))
            persisted.tags.removeAll { tag in
                removedNames.contains { LibraryTag.isSameName($0, tag.name) }
                    && !usedNames.contains { LibraryTag.isSameName($0, tag.name) }
                    && !document.isTagUsed(tag.name, ignoringItems: readableIDs)
            }
        }
        let merged = try document.merging(persisted, carried: carriedRecords)
        let data = try LibraryDocument.serialized(merged)

        if document.schemaVersion < LibraryEnvelope.currentSchemaVersion {
            try backUpBeforeUpgrade()
        }
        try writeAtomically(data)

        let keptIDs = Set(persisted.items.map(\.id))
        for (id, record) in document.rawRecords(inArray: "items") where !keptIDs.contains(id) {
            carriedRecords[id] = record
        }
        for item in document.envelope.items where !keptIDs.contains(item.id) {
            carriedItemTags[item.id] = document.envelope.tags.filter { tag in
                item.tags.contains { LibraryTag.isSameName($0, tag.name) }
            }
        }
        let keptTagIDs = Set(persisted.tags.map(\.id))
        for (id, record) in document.rawRecords(inArray: "tags") where !keptTagIDs.contains(id) {
            carriedRecords[id] = record
        }
        return persisted
    }

    /// Reads, changes and writes in one step, so a change that was saved in
    /// the meantime by another caller is never overwritten with older data.
    /// Nothing is written when `change` leaves the library as it was.
    @discardableResult
    public func mutate(_ change: @Sendable (inout LibraryEnvelope) throws -> Void) throws -> LibraryEnvelope {
        let original = try load()
        var updated = original
        try change(&updated)
        if updated != original {
            return try persist(updated)
        }
        return updated
    }

    /// Inserts or replaces an item by stable library id. It is the only
    /// mutation used by queue callbacks, so repeated callbacks never create
    /// duplicate records.
    public func upsert(_ item: LibraryItem) throws {
        var envelope = try load()
        if let index = envelope.items.firstIndex(where: { $0.id == item.id }) {
            envelope.items[index] = item
        } else {
            envelope.items.append(item)
            if let tags = carriedItemTags[item.id] {
                Self.restoreTags(of: item, from: tags, in: &envelope)
            }
        }
        try save(envelope)
    }

    /// Puts a removed item back. A record that has the same id by now, for
    /// example from a restored backup, is newer and stays as it is.
    public func insertIfAbsent(_ item: LibraryItem) throws {
        let tags = carriedItemTags[item.id] ?? []
        try mutate { library in
            guard !library.items.contains(where: { $0.id == item.id }) else { return }
            library.items.append(item)
            Self.restoreTags(of: item, from: tags, in: &library)
        }
    }

    private static func restoreTags(of item: LibraryItem, from carried: [LibraryTag], in library: inout LibraryEnvelope) {
        for name in item.tags where !library.tags.contains(where: { LibraryTag.isSameName($0.name, name) }) {
            if let tag = carried.first(where: { LibraryTag.isSameName($0.name, name) }),
               !library.tags.contains(where: { $0.id == tag.id }) {
                library.tags.append(tag)
            } else {
                library.tags.append(LibraryTag(name: name))
            }
        }
    }

    // MARK: - Edits by the person
    //
    // Each edit changes one field of the item as it is stored now. The caller's
    // copy may be older than what a running task has just saved. An item that
    // was removed in the meantime is left alone.

    public func setPinned(_ pinned: Bool, itemID: UUID) throws {
        try updateItem(itemID) { $0.isPinned = pinned }
    }

    public func setNote(_ note: String?, itemID: UUID) throws {
        try updateItem(itemID) { $0.note = note }
    }

    public func addTag(_ tag: String, itemID: UUID) throws {
        try mutate { library in
            guard let index = library.items.firstIndex(where: { $0.id == itemID }),
                  !library.items[index].tags.contains(where: { LibraryTag.isSameName($0, tag) }) else { return }
            library.items[index].tags.append(tag)
            if !library.tags.contains(where: { LibraryTag.isSameName($0.name, tag) }) {
                library.tags.append(LibraryTag(name: tag))
            }
        }
    }

    /// A tag that no item uses any more also leaves the library.
    public func removeTag(_ tag: String, itemID: UUID) throws {
        try mutate { library in
            guard let index = library.items.firstIndex(where: { $0.id == itemID }) else { return }
            library.items[index].tags.removeAll { LibraryTag.isSameName($0, tag) }
        }
    }

    /// Points an artifact at the file the person picked. Nothing changes when
    /// the artifact was replaced in the meantime.
    public func relinkArtifact(
        _ original: LibraryArtifact,
        to replacement: LibraryArtifact,
        itemID: UUID,
        versionID: UUID,
        now: Date = Date()
    ) throws {
        try updateItem(itemID) { item in
            guard let versionIndex = item.versions.firstIndex(where: { $0.id == versionID }),
                  let artifactIndex = item.versions[versionIndex].artifacts.firstIndex(of: original) else { return }
            item.versions[versionIndex].artifacts[artifactIndex] = replacement

            // Re-linking a completed output is a resolved recovery. If the
            // pipeline had not completed, make the remaining work explicit
            // instead of silently declaring it finished.
            var processing = item.versions[versionIndex].processing
            if processing.attention?.resolvedKind == .fileMissing {
                if processing.stage == .complete || processing.progress >= 1 {
                    processing.state = .completed
                    processing.stage = .complete
                    processing.progress = 1
                    processing.attention = nil
                } else {
                    processing.state = .failed
                    processing.attention = ProcessingAttention(
                        kind: .processingFailed,
                        primaryAction: .retry,
                        stage: processing.stage
                    )
                }
                processing.updatedAt = now
                item.versions[versionIndex].processing = processing
            }
            item.updatedAt = now
        }
    }

    private func updateItem(_ itemID: UUID, _ change: @Sendable (inout LibraryItem) -> Void) throws {
        try mutate { library in
            guard let index = library.items.firstIndex(where: { $0.id == itemID }) else { return }
            change(&library.items[index])
        }
    }

    /// Removing an index record intentionally does not touch media files. The
    /// caller can retain the returned value and put it back with
    /// `insertIfAbsent` for an undo action; moving a file to the Trash is a
    /// separate UI flow.
    @discardableResult
    public func remove(itemID: UUID) throws -> LibraryItem? {
        var envelope = try load()
        guard let index = envelope.items.firstIndex(where: { $0.id == itemID }) else {
            return nil
        }
        let removed = envelope.items.remove(at: index)
        try save(envelope)
        return removed
    }

    /// Applies a runtime update to the selected version without serialising a
    /// QueueItem or its AppSettings snapshot.
    public func updateProcessing(
        itemID: UUID,
        versionID: UUID,
        processing: ProcessingSummary
    ) throws {
        var envelope = try load()
        guard let itemIndex = envelope.items.firstIndex(where: { $0.id == itemID }) else {
            throw LibraryStoreError.missingLibraryItem(itemID)
        }
        guard let versionIndex = envelope.items[itemIndex].versions.firstIndex(where: { $0.id == versionID }) else {
            throw LibraryStoreError.missingLibraryVersion(versionID)
        }

        envelope.items[itemIndex].versions[versionIndex].processing = processing
        envelope.items[itemIndex].updatedAt = processing.updatedAt
        try save(envelope)
    }

    /// A task cannot be safely continued after process termination because its
    /// downloader/ASR state is in memory. Mark it honestly as interrupted and
    /// let the user explicitly restart it.
    ///
    /// `resumedVersionIDs`: versions a job record put back into the queue after a force
    /// quit (M4b S5); they are left as they are.
    @discardableResult
    public func markActiveItemsInterrupted(
        now: Date = Date(),
        excludingVersionIDs resumedVersionIDs: Set<UUID> = []
    ) throws -> Int {
        var envelope = try load()
        var changedCount = 0

        for itemIndex in envelope.items.indices {
            if let latest = envelope.items[itemIndex].latestVersion, resumedVersionIDs.contains(latest.id) {
                continue
            }
            if interruptIfRunning(&envelope.items[itemIndex], now: now) {
                changedCount += 1
            }
        }

        if changedCount > 0 {
            try save(envelope)
        }
        return changedCount
    }

    private func interruptIfRunning(_ item: inout LibraryItem, now: Date) -> Bool {
        guard let versionIndex = latestVersionIndex(in: item),
              item.versions[versionIndex].processing.state.isRunning else {
            return false
        }
        item.versions[versionIndex].processing.state = .interrupted
        item.versions[versionIndex].processing.stage = .recovery
        item.versions[versionIndex].processing.attention = ProcessingAttention(
            kind: .interrupted,
            primaryAction: .restart,
            stage: .recovery,
            occurredAt: now
        )
        item.versions[versionIndex].processing.updatedAt = now
        item.updatedAt = now
        return true
    }

    /// Every artifact path the library file mentions, including records this
    /// version cannot read.
    public func knownArtifactPaths() throws -> Set<String> {
        try readDocument().artifactPaths
    }

    /// Every artifact the library file mentions, as folder and path together
    /// (`LibraryDocument.locationKey`), so the same name in two download
    /// folders counts as two files.
    public func knownArtifactLocations() throws -> Set<String> {
        try readDocument().artifactLocations
    }

    /// Reads a former downloads directory without moving any files or creating
    /// library records. The UI can show this count first and ask the user to
    /// confirm import.
    /// `rootPath`: what to record as the candidates' folder (nil for the
    /// default downloads folder).
    public func discoverLegacyDownloads(at rootURL: URL, rootPath: String? = nil) throws -> [LibraryRecoveredCandidate] {
        let root = rootURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "flv", "ts"]
        var candidates: [LibraryRecoveredCandidate] = []
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"

        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: keys)
            guard values?.isRegularFile == true,
                  values?.isSymbolicLink != true,
                  videoExtensions.contains(fileURL.pathExtension.lowercased()),
                  !Self.isDownloadIntermediate(fileURL),
                  fileURL.standardizedFileURL.path.hasPrefix(rootPrefix) else {
                continue
            }

            let relativePath = String(fileURL.standardizedFileURL.path.dropFirst(rootPrefix.count))
            guard (try? LibraryArtifact(role: .video, relativePath: relativePath)) != nil else {
                continue
            }
            candidates.append(
                LibraryRecoveredCandidate(
                    title: fileURL.deletingPathExtension().lastPathComponent,
                    relativePath: relativePath,
                    size: values?.fileSize.map(Int64.init),
                    modifiedAt: values?.contentModificationDate,
                    rootPath: rootPath
                )
            )
        }

        return candidates.sorted {
            $0.relativePath.compare($1.relativePath, options: [.literal]) == .orderedAscending
        }
    }

    /// A single stream or an unfinished merge that yt-dlp left behind, such as
    /// `Title [id].f137.mp4` or `Title [id].temp.mp4`. Only names that Moongate
    /// itself gives a download match, so nobody's own file is skipped. The same
    /// goes for `Title.transcoding.1A2B3C4D.mp4`, a conversion cut off by a quit.
    private static func isDownloadIntermediate(_ url: URL) -> Bool {
        DownloadIntermediateNaming.isSeparateStream(fileName: url.lastPathComponent)
            || url.deletingPathExtension().lastPathComponent.range(
                of: #"\.transcoding\.[0-9A-F]{8}$"#,
                options: .regularExpression
            ) != nil
    }

    /// Creates stable recovered records only after the user has confirmed the
    /// candidates. Re-importing the same list is idempotent by artifact path.
    @discardableResult
    public func importRecovered(_ candidates: [LibraryRecoveredCandidate], now: Date = Date()) throws -> Int {
        var envelope = try load()
        var knownLocations = try readDocument().artifactLocations
        var importedCount = 0

        for candidate in candidates where knownLocations.insert(candidate.id).inserted {
            let artifact = try LibraryArtifact(
                role: .video,
                relativePath: candidate.relativePath,
                size: candidate.size,
                modifiedAt: candidate.modifiedAt
            )
            let timestamp = candidate.modifiedAt ?? now
            let processing = ProcessingSummary(
                state: .completed,
                stage: .recovery,
                progress: 1,
                updatedAt: timestamp
            )
            let version = LibraryVersion(
                number: 1,
                processing: processing,
                artifacts: [artifact],
                createdAt: timestamp,
                rootPath: candidate.rootPath
            )
            envelope.items.append(
                LibraryItem(
                    title: candidate.title,
                    tags: [Self.recoveredTagName],
                    versions: [version],
                    createdAt: timestamp,
                    updatedAt: timestamp
                )
            )
            importedCount += 1
        }

        if importedCount > 0 {
            if !envelope.tags.contains(where: { LibraryTag.isSameName($0.name, Self.recoveredTagName) }) {
                envelope.tags.append(LibraryTag(name: Self.recoveredTagName))
            }
            try save(envelope)
        }
        return importedCount
    }

    /// Stored in library files; never translate or rename it.
    private static let recoveredTagName = "已恢复"

    /// A record exactly as `importRecovered` creates it. It holds nothing but
    /// the file's own name and date, so nobody's work is lost with it.
    private static func isBareRecoveredRecord(_ item: LibraryItem) -> Bool {
        guard item.versions.count == 1, let version = item.versions.first,
              version.number == 1,
              version.artifacts.count == 1, let artifact = version.artifacts.first,
              artifact.role == .video else {
            return false
        }
        let fileName = (artifact.relativePath as NSString).lastPathComponent
        return version.processing.state == .completed
            && version.processing.stage == .recovery
            && version.processing.attention == nil
            && version.processing.actualModels == LibraryActualModels()
            && version.processing.configuration == LibraryProcessingConfiguration()
            && item.title == (fileName as NSString).deletingPathExtension
            && item.tags == [recoveredTagName]
            && item.source == nil
            && item.thumbnail == nil
            && item.note == nil
            && !item.isPinned
            && item.updatedAt == item.createdAt
    }

    // MARK: - Backups

    /// Copies of the library next to the live file, newest first.
    public func backups() throws -> [LibraryBackup] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys)
        )
        return urls.compactMap { url -> LibraryBackup? in
            guard isBackupFile(url),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                return nil
            }
            let date = Self.timestamp(inFileName: url.lastPathComponent)
                ?? values.contentModificationDate
                ?? Date(timeIntervalSince1970: 0)
            do {
                let document = try LibraryDocument(data: Data(contentsOf: url))
                return LibraryBackup(
                    url: url,
                    date: date,
                    itemCount: document.envelope.items.count,
                    unreadableItemCount: document.unreadableItemCount,
                    readability: .readable
                )
            } catch LibraryStoreError.unsupportedSchemaVersion {
                return LibraryBackup(url: url, date: date, itemCount: 0, readability: .newerVersion)
            } catch {
                return LibraryBackup(url: url, date: date, itemCount: 0, readability: .damaged)
            }
        }
        .sorted { $0.date == $1.date ? $0.url.path < $1.url.path : $0.date > $1.date }
    }

    /// Adds the videos from a backup that the library does not have. A bare
    /// record made by finding the same file on disk gives way to the backup's
    /// record; every other existing record stays as it is. The backup is only
    /// read, and importing it again adds nothing. Returns the number of
    /// restored videos.
    @discardableResult
    public func importBackup(at url: URL, now: Date = Date()) throws -> Int {
        guard isBackupFile(url) else { throw LibraryStoreError.unreadableBackup }
        var envelope = try load()
        let live = try readDocument()

        let backup: LibraryDocument
        do {
            backup = try LibraryDocument(data: Data(contentsOf: url))
        } catch LibraryDocument.ParseError.damaged {
            throw LibraryStoreError.unreadableBackup
        }
        var restored = backup.envelope
        try migrate(&restored)

        var knownIDs = live.itemIDs
        let knownLocations = live.artifactLocations
        func locations(of item: LibraryItem) -> Set<String> {
            Set(item.versions.flatMap { version in
                version.artifacts.map {
                    LibraryDocument.locationKey(rootPath: version.rootPath, relativePath: $0.relativePath)
                }
            })
        }
        let liveRecords = live.rawRecords(inArray: "items")
        var bareIDs = Set(envelope.items.filter { item in
            Self.isBareRecoveredRecord(item)
                && liveRecords[item.id].map(LibraryDocument.isFullyUnderstood) == true
        }.map(\.id))
        var replacedIDs = Set<UUID>()
        var imported: [LibraryItem] = []
        for var item in restored.items where !knownIDs.contains(item.id) {
            let itemLocations = locations(of: item)
            // Another bare record would add nothing to the one that is there.
            let replaced = Self.isBareRecoveredRecord(item) ? [] : envelope.items.filter { existing in
                bareIDs.contains(existing.id)
                    && locations(of: existing).isSubset(of: itemLocations)
            }.map(\.id)
            // A record without files has nothing that could already be known.
            guard !replaced.isEmpty || itemLocations.isEmpty || !itemLocations.isSubset(of: knownLocations) else { continue }
            knownIDs.insert(item.id)
            _ = interruptIfRunning(&item, now: now)
            imported.append(item)

            if let position = envelope.items.firstIndex(where: { replaced.contains($0.id) }) {
                envelope.items[position] = item
                envelope.items.removeAll { replaced.contains($0.id) }
                bareIDs.subtract(replaced)
                replacedIDs.formUnion(replaced)
            } else {
                envelope.items.append(item)
            }
        }
        guard !imported.isEmpty else { return 0 }

        // The sidebar lists envelope tags, so bring the ones now in use.
        let backupTags = backup.rawRecords(inArray: "tags")
        var tagRecords: [UUID: LibraryDocument.Object] = [:]
        for name in imported.flatMap(\.tags) where !envelope.tags.contains(where: { LibraryTag.isSameName($0.name, name) }) {
            if let tag = restored.tags.first(where: { LibraryTag.isSameName($0.name, name) }),
               !envelope.tags.contains(where: { $0.id == tag.id }) {
                envelope.tags.append(tag)
                tagRecords[tag.id] = backupTags[tag.id]
            } else {
                envelope.tags.append(LibraryTag(name: name))
            }
        }

        if !replacedIDs.isEmpty,
           !imported.contains(where: { $0.tags.contains { LibraryTag.isSameName($0, Self.recoveredTagName) } }),
           !live.isTagUsed(Self.recoveredTagName, ignoringItems: replacedIDs) {
            envelope.tags.removeAll { LibraryTag.isSameName($0.name, Self.recoveredTagName) }
        }

        let previouslyCarried = carriedRecords
        let importedIDs = Set(imported.map(\.id))
        carriedRecords.merge(
            backup.rawRecords(inArray: "items").filter { importedIDs.contains($0.key) }
        ) { _, record in record }
        carriedRecords.merge(tagRecords) { _, record in record }
        // The imported raw records were only needed for this write. Keep any
        // records carried out by the write itself for a subsequent undo.
        defer {
            for id in importedIDs.union(tagRecords.keys) {
                carriedRecords[id] = previouslyCarried[id]
            }
        }
        try save(envelope)
        return imported.count
    }

    /// `library.<anything>.json`, never the live file.
    private func isBackupFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        let liveName = fileURL.lastPathComponent
        let stem = fileURL.deletingPathExtension().lastPathComponent
        return name != liveName
            && name.hasPrefix(stem + ".")
            && name.hasSuffix(".json")
            && name.count > liveName.count
            && url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
    }

    private static func timestampFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter
    }

    private static func timestamp(inFileName name: String) -> Date? {
        guard let range = name.range(of: "[0-9]{8}T[0-9]{6}Z", options: .regularExpression) else { return nil }
        return timestampFormatter().date(from: String(name[range]))
    }

    // MARK: - Reading and migration

    private func readDocument() throws -> LibraryDocument {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            // Only a file that is really absent is an empty library. Any other
            // read error reaches the caller.
            unreadableItemCount = 0
            return LibraryDocument()
        }
        let document: LibraryDocument
        do {
            document = try LibraryDocument(data: data)
        } catch LibraryDocument.ParseError.damaged {
            damagedFileURL = try backupCorruptLibrary()
            unreadableItemCount = 0
            return LibraryDocument()
        }
        unreadableItemCount = document.unreadableItemCount
        return document
    }

    /// Returns whether a record changed, not only the version number.
    @discardableResult
    private func migrate(_ envelope: inout LibraryEnvelope) throws -> Bool {
        guard envelope.schemaVersion <= LibraryEnvelope.currentSchemaVersion else {
            throw LibraryStoreError.unsupportedSchemaVersion(envelope.schemaVersion)
        }
        let original = envelope

        // v1 did not persist raw queue error strings. Preserve its state but
        // give old attention records a deliberately generic, actionable next
        // step rather than inventing a failure cause.
        while envelope.schemaVersion < LibraryEnvelope.currentSchemaVersion {
            switch envelope.schemaVersion {
            case 0:
                envelope.schemaVersion = 1
            case 1:
                for itemIndex in envelope.items.indices {
                    for versionIndex in envelope.items[itemIndex].versions.indices {
                        let processing = envelope.items[itemIndex].versions[versionIndex].processing
                        guard processing.state.needsAttention,
                              processing.attention == nil else {
                            continue
                        }
                        let kind: ProcessingAttentionKind
                        let action: ProcessingAttentionAction
                        if processing.state == .interrupted {
                            kind = .interrupted
                            action = .restart
                        } else {
                            kind = .needsReview
                            action = .review
                        }
                        envelope.items[itemIndex].versions[versionIndex].processing.attention = ProcessingAttention(
                            kind: kind,
                            primaryAction: action,
                            stage: processing.stage,
                            occurredAt: processing.updatedAt
                        )
                    }
                }
                envelope.schemaVersion = 2
            case 2:
                envelope.schemaVersion = 3
            case 3:
                envelope.schemaVersion = 4
            default:
                throw LibraryStoreError.unsupportedSchemaVersion(envelope.schemaVersion)
            }
        }
        return envelope.items != original.items
    }

    // MARK: - Writing

    /// Keeps the exact bytes of an older file before it is replaced for the
    /// first time. The caller must not write when this throws.
    private func backUpBeforeUpgrade() throws {
        do {
            let original = try Data(contentsOf: fileURL)
            let prefix = "library.before-v\(LibraryEnvelope.currentSchemaVersion)-"
            let existing = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(prefix) }
            // A write that failed after its backup must not leave one more
            // copy behind on every retry.
            guard !existing.contains(where: { (try? Data(contentsOf: $0)) == original }) else { return }

            let stem = prefix + Self.timestampFormatter().string(from: Date())
            var backupURL = directory.appendingPathComponent(stem + ".json")
            var suffix = 2
            while FileManager.default.fileExists(atPath: backupURL.path) {
                backupURL = directory.appendingPathComponent("\(stem)-\(suffix).json")
                suffix += 1
            }
            try writeAtomically(original, to: backupURL)
            guard try Data(contentsOf: backupURL) == original else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            throw LibraryStoreError.upgradeBackupFailed(error.localizedDescription)
        }
    }

    private func writeAtomically(_ data: Data) throws {
        try writeAtomically(data, to: fileURL)
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        if let injectedDataWriter {
            try injectedDataWriter(data, destination)
            return
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporaryURL = directory.appendingPathComponent(".library-\(UUID().uuidString).tmp")
        #if os(Windows)
        let attributes: [FileAttributeKey: Any]? = nil
        #else
        let attributes: [FileAttributeKey: Any]? = [.posixPermissions: 0o600]
        #endif
        guard fileManager.createFile(atPath: temporaryURL.path, contents: data, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown)
        }

        do {
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporaryURL)
            } else {
                try fileManager.moveItem(at: temporaryURL, to: destination)
            }
            #if !os(Windows)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            #endif
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
    }

    private func backupCorruptLibrary() throws -> URL {
        let fileManager = FileManager.default
        let backupURL = directory.appendingPathComponent(
            "library.corrupt-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json"
        )
        do {
            try fileManager.moveItem(at: fileURL, to: backupURL)
            #if !os(Windows)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            #endif
            return backupURL
        } catch {
            throw LibraryStoreError.corruptBackupFailed(error.localizedDescription)
        }
    }

    private func latestVersionIndex(in item: LibraryItem) -> Int? {
        item.versions.indices.max { lhs, rhs in
            let left = item.versions[lhs]
            let right = item.versions[rhs]
            return left.number == right.number ? left.createdAt < right.createdAt : left.number < right.number
        }
    }
}
