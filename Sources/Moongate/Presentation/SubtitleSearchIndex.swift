import Foundation
import MoongateCore

/// Where one item's subtitle is read from: its latest version and the
/// library folder its files are relative to. `key` tracks the transcript's
/// recorded version and paths, revisions, and separate screen text.
struct SubtitleSource: Sendable, Equatable {
    let itemID: UUID
    let version: LibraryVersion
    let root: URL
    let key: String
    /// The on-screen translations and term glosses of this version, when it
    /// has a place for them: the file recorded with the version, else the one
    /// that would sit beside the translated subtitle. The file may not exist.
    let screenTextURL: URL?

    /// What search reads and what makes an item have subtitles at all. The
    /// screen text file is deliberately not one of them.
    static let subtitleRoles: Set<LibraryArtifactRole> = [.subtitleDocument, .translatedSubtitle, .sourceSubtitle]

    /// nil when the latest version lists no subtitle at all.
    /// `modificationDate` reads a file's date (tests pass their own).
    init?(
        item: LibraryItem,
        root: URL,
        modificationDate: (URL) -> Date? = SubtitleSource.fileModificationDate
    ) {
        guard let version = item.latestVersion else { return nil }
        let paths = version.artifacts
            .filter { Self.subtitleRoles.contains($0.role) }
            .map { "\($0.role.rawValue):\($0.relativePath)" }
        guard !paths.isEmpty else { return nil }
        itemID = item.id
        self.version = version
        // `root` is the default folder; a version made in another one says so.
        let versionRoot = version.root(default: root)
        self.root = versionRoot
        // A correction rewrites the files in place; its date tells a cached
        // read is stale.
        let revised = version.subtitlesRevisedAt.map { String($0.timeIntervalSinceReferenceDate) } ?? ""
        let screenTextURL = Self.screenTextURL(for: version, root: versionRoot)
        self.screenTextURL = screenTextURL
        // The screen text file is written and edited apart from the subtitle,
        // so its own date is part of the key. Without the file the key is
        // what it always was.
        let screenText = screenTextURL.flatMap { url in
            modificationDate(url).map { "screenText:\(url.path)@\($0.timeIntervalSinceReferenceDate)" }
        }
        key = ([version.id.uuidString, version.processing.configuration.targetLanguage ?? "", revised] + paths
            + (screenText.map { [$0] } ?? []))
            .joined(separator: "|")
    }

    /// Search's own edition. The shared transcript key is deliberately left
    /// alone: loading order, fallbacks and screen text have different clients.
    struct SearchEdition: Equatable, Sendable {
        let rootPath: String
        let versionID: UUID
        let targetLanguage: String?
        let style: String?
        let revisedAt: Date?
        let retimedAt: Date?
        // The declared order is significant to the existing fallback loader.
        let artifacts: [LibraryArtifact]
        let files: [File]

        struct File: Equatable, Sendable {
            let url: URL
            let revision: FileRevision?
        }
    }

    struct FileRevision: Equatable, Sendable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
            changedSeconds = Int64(info.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        }
    }

    /// Metadata only, once per distinct declared subtitle/fallback path. A
    /// missing file has a nil revision and becomes a new edition if restored.
    func searchEdition(fileRevision: (URL) -> FileRevision? = FileRevision.init) -> SearchEdition {
        let artifacts = version.artifacts.filter { Self.subtitleRoles.contains($0.role) }
        var seen: Set<URL> = []
        var files: [SearchEdition.File] = []
        for artifact in artifacts {
            guard let url = LibraryFileLocation.url(for: artifact, root: root) else { continue }
            let candidates = artifact.role == .subtitleDocument ? [url]
                : [url, SubtitleDocument.sidecarURL(forTranslatedSubtitle: url).standardizedFileURL]
            for candidate in candidates where seen.insert(candidate).inserted {
                files.append(.init(url: candidate, revision: fileRevision(candidate)))
            }
        }
        let configuration = version.processing.configuration
        return SearchEdition(
            rootPath: root.standardizedFileURL.path, versionID: version.id,
            targetLanguage: configuration.targetLanguage, style: configuration.subtitleStyle,
            revisedAt: version.subtitlesRevisedAt, retimedAt: version.subtitlesRetimedAt,
            artifacts: artifacts, files: files
        )
    }

    /// Cue positions alone cannot distinguish these subtitle editions.
    var transcriptReadIntent: TranscriptFileReads.Intent {
        let artifacts = version.artifacts.filter { Self.subtitleRoles.contains($0.role) }.map {
            TranscriptFileReads.Edition.Artifact(id: $0.id, role: $0.role.rawValue, path: $0.relativePath)
        }
        let subtitleFiles = artifacts.filter { $0.role != LibraryArtifactRole.subtitleDocument.rawValue }
        let edition = TranscriptFileReads.Edition(
            itemID: itemID, versionID: version.id, root: root.standardizedFileURL,
            targetLanguage: version.processing.configuration.targetLanguage,
            artifacts: subtitleFiles.isEmpty ? artifacts : subtitleFiles
        )
        return TranscriptFileReads.Intent(edition: edition, key: key, artifacts: artifacts)
    }

    /// Reads the files; call it off the main thread.
    func load() -> SubtitleDocument? { loadResolved()?.document }

    /// Also retain which fallback really supplied the text shown to the editor.
    func loadResolved() -> LoadedSubtitleDocument? {
        let root = root
        return SubtitleRevisionFiles.load(for: version, resolve: { LibraryFileLocation.url(for: $0, root: root) })
    }

    /// Reads the screen text file; call it off the main thread. nil when
    /// there is none or it cannot be trusted.
    func loadScreenText() -> ScreenTextDocument? {
        screenTextURL.flatMap(Self.loadScreenText(from:))
    }

    /// Reads a screen text file of a believable size.
    static func loadScreenText(from url: URL) -> ScreenTextDocument? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size <= maximumScreenTextFileSize else { return nil }
        return ScreenTextDocument.load(from: url)
    }

    /// Far above any real file (a long video's is a few hundred kilobytes).
    static let maximumScreenTextFileSize = 16 * 1024 * 1024

    /// Never outside the library folder: both candidates come from artifact
    /// paths that `LibraryFileLocation` has checked.
    static func screenTextURL(for version: LibraryVersion, root: URL) -> URL? {
        let target = version.processing.configuration.targetLanguage?.lowercased()
        let translated = version.artifacts.filter { $0.role == .translatedSubtitle }
        // With several translations, the one in the version's target language.
        let subtitle = translated.first { artifact in
            target.map { artifact.relativePath.lowercased().hasSuffix(".\($0).srt") } ?? false
        } ?? translated.first
        let beside = subtitle
            .flatMap { LibraryFileLocation.url(for: $0, root: root) }
            .map(ScreenTextDocument.sidecarURL(forTranslatedSubtitle:))
        let recorded = version.artifacts
            .filter { $0.role == .screenText }
            .compactMap { LibraryFileLocation.url(for: $0, root: root) }
        return recorded.first { $0 == beside } ?? recorded.first ?? beside
    }

    static func fileModificationDate(_ url: URL) -> Date? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
    }
}

enum LibraryFileLocation {
    /// The artifact's file, or nil when its path leaves the library folder.
    static func url(for artifact: LibraryArtifact, root: URL) -> URL? {
        url(forRelativePath: artifact.relativePath, root: root)
    }

    static func url(forRelativePath relativePath: String, root: URL) -> URL? {
        let root = root.standardizedFileURL
        let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else { return nil }
        return candidate
    }
}

struct SubtitleSearchMatch: Equatable, Sendable {
    let itemID: UUID
    let text: String
    let startSeconds: Double
    let edition: SubtitleSource.SearchEdition
    let query: String
    fileprivate let queryID: UUID

    var versionID: UUID { edition.versionID }
    var formattedTime: String { Transcript.timeLabel(startSeconds) }

    @MainActor func accessibilityLabel(localizer: Localizer) -> String {
        localizer.t(L.Library.subtitleSearchMatch, formattedTime, text)
    }
}

/// Bounded runs of folded lines keep misses a contiguous string scan. Only
/// lines changed by folding need a second copy for display.
struct IndexedSubtitle: Sendable {
    struct Hit: Sendable {
        let text: String
        let start: Double
    }

    private struct Line: Sendable {
        let end: Int
        let start: Double
        let original: String?
    }

    private struct Chunk: Sendable {
        var folded = ""
        var lines: [Line] = []
    }

    private var chunks: [Chunk] = []

    init(_ document: SubtitleDocument) {
        var chunk = Chunk()
        // SubtitleDocument normalizes cue order by start time.
        for cue in document.cues where cue.start >= 0 && cue.start < Double(Int.max) && cue.end > cue.start {
            for caption in [cue.shownTranslation, cue.shownOriginal].compactMap({ $0 }) {
                for line in caption.split(whereSeparator: \.isNewline) {
                    let original = line.trimmingCharacters(in: .whitespaces)
                    let folded = LibraryProjection.foldedForSearch(original)
                    guard !folded.isEmpty else { continue }
                    chunk.folded.append(folded)
                    chunk.lines.append(.init(
                        end: chunk.folded.utf8.count,
                        start: cue.start,
                        original: original.utf8.elementsEqual(folded.utf8) ? nil : original
                    ))
                    chunk.folded.append("\n")
                    if chunk.lines.count == 64 {
                        chunks.append(chunk)
                        chunk = Chunk()
                    }
                }
            }
        }
        if !chunk.lines.isEmpty { chunks.append(chunk) }
    }

    func firstMatch(for needle: String) -> Hit? {
        guard !needle.isEmpty, !needle.contains(where: \.isNewline) else { return nil }
        for chunk in chunks {
            guard !Task.isCancelled else { return nil }
            guard let range = chunk.folded.range(of: needle, options: .literal) else { continue }
            let bytes = chunk.folded.utf8
            let offset = bytes.distance(from: bytes.startIndex, to: range.lowerBound)
            var beginning = 0
            for line in chunk.lines {
                if offset < line.end {
                    let text = line.original ?? String(decoding: bytes.dropFirst(beginning).prefix(line.end - beginning),
                                                       as: UTF8.self)
                    return Hit(text: text, start: line.start)
                }
                beginning = line.end + 1
            }
        }
        return nil
    }
}

/// The subtitle text of every item, for library search. Read lazily (only
/// once someone searches), off the main thread, and once per observed edition.
/// Matching runs off the main thread too: the main actor only ever receives
/// one hit per item, so typing never scans subtitle text there.
@MainActor
final class SubtitleSearchIndex {
    enum Status: Equatable {
        case idle, searching, complete, incomplete
    }

    private(set) var texts: [UUID: IndexedSubtitle] = [:]
    /// The key of what is read or being read, per item.
    private var editions: [UUID: SubtitleSource.SearchEdition] = [:]
    private var sourcesByID: [UUID: SubtitleSource] = [:]
    private var fileOwners: [String: Set<UUID>] = [:]
    private var running: [UUID: Task<Void, Never>] = [:]
    /// Tickets of the editions still desired by the current search. Physical
    /// reads outlive retirement until the synchronous parser actually returns.
    private var reading: [UUID: UUID] = [:]
    private var slots: [UUID: ReadSlot] = [:]
    private var deferred: [UUID: ReadRequest] = [:]
    private var unreadable: Set<UUID> = []
    private let read: @Sendable (SubtitleSource) -> SubtitleDocument?
    private let debounce: Duration

    /// Bumped whenever `texts` changes, so a finished match knows it is stale.
    private var generation = 0
    /// The query (trimmed) the caller wants matched; empty when not searching.
    private var wantedQuery = ""
    private var queryID = UUID()
    /// What the running or last match was started for.
    private var scheduled: (query: String, generation: Int)?
    private var matchTask: Task<Void, Never>?
    /// The last finished match, and the query it answers.
    private var matched: (query: String, queryID: UUID?, generation: Int, hits: [UUID: SubtitleSearchMatch]) =
        ("", nil, -1, [:])

    /// Called on the main actor after new text arrived or a match finished
    /// with a different result.
    var onChange: (() -> Void)?
    /// An unchanged result set can still finish, or be missing unreadable text.
    var onStatusChange: (() -> Void)?

    init(
        debounce: Duration = .milliseconds(150),
        read: @escaping @Sendable (SubtitleSource) -> SubtitleDocument? = { $0.load() }
    ) {
        self.debounce = debounce
        self.read = read
    }

    private typealias Prepared = (source: SubtitleSource, edition: SubtitleSource.SearchEdition)

    private struct ReadRequest: Sendable {
        let token = UUID()
        let source: SubtitleSource
        let edition: SubtitleSource.SearchEdition
        var itemID: UUID { source.itemID }
    }

    private enum ReadSlot: Equatable {
        case reserved(UUID), parsing(UUID)
    }

    private struct FileSnapshot {
        private var revisions: [URL: SubtitleSource.FileRevision?] = [:]

        mutating func revision(_ url: URL) -> SubtitleSource.FileRevision? {
            if let cached = revisions[url] { return cached }
            let revision = SubtitleSource.FileRevision(url)
            revisions.updateValue(revision, forKey: url) // Retain missing files too.
            return revision
        }
    }

    private func snapshot(_ sources: [SubtitleSource]) -> [Prepared] {
        var files = FileSnapshot()
        return sources.map { source in
            (source, source.searchEdition(fileRevision: { files.revision($0) }))
        }
    }

    /// Starts reading what is new or changed and forgets items that are gone.
    func prepare(_ sources: [SubtitleSource]) {
        let prepared = snapshot(sources)
        var wanted: [UUID: SubtitleSource] = [:]
        var owners: [String: Set<UUID>] = [:]
        for (source, edition) in prepared {
            wanted[source.itemID] = source
            for file in edition.files {
                owners[file.url.path, default: []].insert(source.itemID)
            }
        }
        sourcesByID = wanted
        fileOwners = owners
        update(prepared, missing: Set(editions.keys.filter { wanted[$0] == nil }))
    }

    /// FSEvents already watches the download folders. Only writes to a
    /// previously declared subtitle candidate can refresh its owning items.
    @discardableResult
    func refreshWrittenFiles(_ paths: Set<String>) -> Bool {
        var affected: Set<UUID> = []
        for path in paths {
            let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
            if let owners = fileOwners[normalized] { affected.formUnion(owners) }
        }
        guard !affected.isEmpty else { return false }
        return update(snapshot(affected.compactMap { sourcesByID[$0] }))
    }

    @discardableResult
    private func update(_ prepared: [Prepared], missing: Set<UUID> = []) -> Bool {
        let pending = prepared.filter { editions[$0.source.itemID] != $0.edition }
        let retired = missing.union(pending.map { $0.source.itemID })
        var removedText = false
        // A different edition must lose both the cached text and old hit
        // membership before a query can scan or reuse them while its read waits.
        for id in retired {
            editions[id] = nil
            retireRead(id)
            unreadable.remove(id)
            if texts.removeValue(forKey: id) != nil { removedText = true }
        }
        for id in retired { matched.hits[id] = nil }
        if removedText {
            generation += 1
            scheduleMatch()
        }
        guard !pending.isEmpty else { return !retired.isEmpty }
        var ready: [ReadRequest] = []
        for (source, edition) in pending {
            let request = ReadRequest(source: source, edition: edition)
            let id = request.itemID
            editions[id] = edition
            reading[id] = request.token
            if case .parsing = slots[id] {
                // An older revision really is reading this item. Drop any
                // intermediate deferred revision, not the physical slot.
                deferred[id] = request
            } else {
                slots[id] = .reserved(request.token)
                ready.append(request)
            }
        }
        startBatch(ready)
        return true
    }

    private func retireRead(_ id: UUID) {
        reading[id] = nil
        deferred[id] = nil
        if case .reserved = slots[id] { slots[id] = nil }
    }

    private func beginParse(_ request: ReadRequest) -> Bool {
        let id = request.itemID
        guard reading[id] == request.token, slots[id] == .reserved(request.token) else { return false }
        slots[id] = .parsing(request.token)
        return true
    }

    private func endParse(_ request: ReadRequest) {
        let id = request.itemID
        guard slots[id] == .parsing(request.token) else { return }
        slots[id] = nil
        if let next = deferred.removeValue(forKey: id), reading[id] == next.token {
            slots[id] = .reserved(next.token)
            startBatch([next])
        }
    }

    private func startBatch(_ ready: [ReadRequest]) {
        guard !ready.isEmpty else { return }
        let read = read
        let batch = UUID()
        let task = Task { [weak self] in
            let results = await Task.detached(priority: .utility) { [weak self] in
                var parsed: [(request: ReadRequest, text: IndexedSubtitle?)] = []
                for request in ready {
                    guard await self?.beginParse(request) == true else { continue }
                    let text = read(request.source).map(IndexedSubtitle.init)
                    await self?.endParse(request)
                    parsed.append((request, text))
                }
                // An early file can change while a later one is being parsed.
                // One last bounded metadata pass; no second parse.
                var files = FileSnapshot()
                return parsed.map { request, text in
                    let current = request.edition.files.allSatisfy { files.revision($0.url) == $0.revision }
                    return (request: request, text: current ? text : nil)
                }
            }.value
            self?.store(results, batch: batch)
        }
        running[batch] = task
    }

    private func store(_ results: [(request: ReadRequest, text: IndexedSubtitle?)], batch: UUID) {
        let oldStatus = status(for: wantedQuery)
        running[batch] = nil
        var changed = false
        for (request, text) in results {
            let id = request.itemID
            guard editions[id] == request.edition, reading[id] == request.token else { continue }
            reading[id] = nil
            if let text {
                texts[id] = text
                changed = true
            } else {
                unreadable.insert(id)
            }
        }
        if changed {
            generation += 1
            scheduleMatch()
        }
        if oldStatus != status(for: wantedQuery) { onStatusChange?() }
    }

    /// Asks for the items whose subtitle contains `query`. Cheap to call on
    /// every projection rebuild: nothing restarts unless the query or the
    /// text changed. An empty query stops matching.
    func search(_ query: String) {
        let next = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !wantedQuery.isEmpty && next.isEmpty {
            // Keep completed text; revoke desired work without pretending an
            // already running synchronous parser can be forcibly stopped.
            for id in Array(reading.keys) {
                editions[id] = nil
                retireRead(id)
            }
        }
        if next != wantedQuery { queryID = UUID() }
        wantedQuery = next
        scheduleMatch()
    }

    /// Readiness for this exact query and the current subtitle editions. This
    /// is separate from displaying the known subset of hits while it works.
    func status(for query: String) -> Status {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .idle }
        guard !editions.isEmpty else { return .complete }
        guard query == wantedQuery, reading.isEmpty,
              matched.queryID == queryID, matched.generation == generation else { return .searching }
        return unreadable.isEmpty ? .complete : .incomplete
    }

    /// Retry even when a failed file has not changed. The next prepare re-reads
    /// failed files, not healthy text or another copy of an in-flight edition.
    func allowRetryForUnreadableFiles() {
        for id in unreadable { editions[id] = nil }
        unreadable.removeAll()
    }

    /// The matching ids to show for `query` right now. A result for an older,
    /// longer query is reused while the new one is computed: everything that
    /// contains the longer text also contains the shorter one, so nothing is
    /// shown that does not match. Anything else waits for its own result.
    func matches(for query: String) -> Set<UUID> {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !matched.query.isEmpty else { return [] }
        if matched.query == query { return Set(matched.hits.keys) }
        let folded = LibraryProjection.foldedForSearch(query)
        return LibraryProjection.foldedForSearch(matched.query).contains(folded) ? Set(matched.hits.keys) : []
    }

    /// Membership can be reused for a shorter query while it runs. Its first
    /// line can be different, so only the current query supplies jump targets.
    var currentHits: [UUID: SubtitleSearchMatch] {
        guard matched.queryID == queryID else { return [:] }
        return matched.hits
    }

    private func scheduleMatch() {
        let query = wantedQuery
        guard !query.isEmpty else {
            matchTask?.cancel()
            matchTask = nil
            scheduled = nil
            return
        }
        if let scheduled, scheduled.query == query, scheduled.generation == generation { return }
        matchTask?.cancel()
        let generation = generation
        let queryID = queryID
        scheduled = (query, generation)
        let texts = texts
        let editions = editions
        let debounce = debounce
        matchTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                let needle = LibraryProjection.foldedForSearch(query)
                var hits: [UUID: SubtitleSearchMatch] = [:]
                for (itemID, text) in texts {
                    guard !Task.isCancelled else { break }
                    guard let edition = editions[itemID], let hit = text.firstMatch(for: needle) else { continue }
                    hits[itemID] = .init(itemID: itemID, text: hit.text, startSeconds: hit.start,
                                         edition: edition, query: query, queryID: queryID)
                }
                return hits
            }
            let hits = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled else { return }
            self?.finishMatch(query: query, queryID: queryID, generation: generation, hits: hits)
        }
    }

    private func finishMatch(query: String, queryID: UUID, generation: Int, hits: [UUID: SubtitleSearchMatch]) {
        // Only the answer to what is wanted now, over the text held now, is kept.
        guard query == wantedQuery, queryID == self.queryID, generation == self.generation else { return }
        let oldStatus = status(for: query)
        // Tell the caller only when what it shows for this query changes.
        let shown = matches(for: query)
        let previousHits = currentHits
        matched = (query, queryID, generation, hits)
        if previousHits != hits || shown != Set(hits.keys) { onChange?() }
        if oldStatus != status(for: query) { onStatusChange?() }
    }

    /// Tests can await a match separately while holding a source read open.
    func settle(includingReads: Bool = true) async {
        while true {
            if includingReads, let task = running.values.first {
                await task.value
            } else if let task = matchTask {
                await task.value
                if matchTask == task { matchTask = nil }
            } else {
                return
            }
        }
    }
}
