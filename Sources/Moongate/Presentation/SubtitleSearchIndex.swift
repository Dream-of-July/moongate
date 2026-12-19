import Foundation
import MoongateCore

/// Where one item's subtitle is read from: its latest version and the
/// library folder its files are relative to. `key` changes whenever the
/// version, its subtitle files or its screen text file change, so a cached
/// read can be reused.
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

/// The subtitle text of every item, for library search. Read lazily (only
/// once someone searches), off the main thread, and once per item version.
/// Matching runs off the main thread too: the main actor only ever receives
/// a set of matching item ids, so typing never scans subtitle text there.
@MainActor
final class SubtitleSearchIndex {
    /// Folded subtitle text per item (see `LibraryProjection.foldedForSearch`).
    private(set) var texts: [UUID: String] = [:]
    /// The key of what is read or being read, per item.
    private var keys: [UUID: String] = [:]
    private var running: [UUID: Task<Void, Never>] = [:]
    private let read: @Sendable (SubtitleSource) -> String?
    private let debounce: Duration

    /// Bumped whenever `texts` changes, so a finished match knows it is stale.
    private var generation = 0
    /// The query (trimmed) the caller wants matched; empty when not searching.
    private var wantedQuery = ""
    /// What the running or last match was started for.
    private var scheduled: (query: String, generation: Int)?
    private var matchTask: Task<Void, Never>?
    /// The last finished match, and the query it answers.
    private var matched: (query: String, ids: Set<UUID>) = ("", [])

    /// Called on the main actor after new text arrived or a match finished
    /// with a different result.
    var onChange: (() -> Void)?

    init(
        debounce: Duration = .milliseconds(150),
        read: @escaping @Sendable (SubtitleSource) -> String? = { $0.load()?.searchableText }
    ) {
        self.debounce = debounce
        self.read = read
    }

    /// Starts reading what is new or changed and forgets items that are gone.
    func prepare(_ sources: [SubtitleSource]) {
        let wanted = Set(sources.map(\.itemID))
        var removed = false
        for id in keys.keys where !wanted.contains(id) {
            keys[id] = nil
            if texts.removeValue(forKey: id) != nil { removed = true }
        }
        if removed {
            generation += 1
            matched.ids.formIntersection(wanted)
            scheduleMatch()
        }
        let pending = sources.filter { keys[$0.itemID] != $0.key }
        guard !pending.isEmpty else { return }
        for source in pending { keys[source.itemID] = source.key }
        let read = read
        let batch = UUID()
        let task = Task { [weak self] in
            let results = await Task.detached(priority: .utility) {
                pending.map { source in
                    (id: source.itemID, key: source.key, text: read(source).map(LibraryProjection.foldedForSearch))
                }
            }.value
            self?.store(results, batch: batch)
        }
        running[batch] = task
    }

    private func store(_ results: [(id: UUID, key: String, text: String?)], batch: UUID) {
        running[batch] = nil
        var changed = false
        // A newer version may have been asked for meanwhile; its own read wins.
        for result in results where keys[result.id] == result.key {
            if texts[result.id] != result.text {
                texts[result.id] = result.text
                changed = true
            }
        }
        guard changed else { return }
        generation += 1
        scheduleMatch()
    }

    /// Asks for the items whose subtitle contains `query`. Cheap to call on
    /// every projection rebuild: nothing restarts unless the query or the
    /// text changed. An empty query stops matching.
    func search(_ query: String) {
        wantedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        scheduleMatch()
    }

    /// The matching ids to show for `query` right now. A result for an older,
    /// longer query is reused while the new one is computed: everything that
    /// contains the longer text also contains the shorter one, so nothing is
    /// shown that does not match. Anything else waits for its own result.
    func matches(for query: String) -> Set<UUID> {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !matched.query.isEmpty else { return [] }
        if matched.query == query { return matched.ids }
        let folded = LibraryProjection.foldedForSearch(query)
        return LibraryProjection.foldedForSearch(matched.query).contains(folded) ? matched.ids : []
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
        scheduled = (query, generation)
        let texts = texts
        let debounce = debounce
        matchTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                LibraryProjection.subtitleMatches(query: query, in: texts)
            }
            let ids = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled else { return }
            self?.finishMatch(query: query, generation: generation, ids: ids)
        }
    }

    private func finishMatch(query: String, generation: Int, ids: Set<UUID>) {
        // Only the answer to what is wanted now, over the text held now, is kept.
        guard query == wantedQuery, generation == self.generation else { return }
        // Tell the caller only when what it shows for this query changes.
        let shown = matches(for: query)
        matched = (query, ids)
        if shown != ids { onChange?() }
    }

    /// Waits for every read and match started so far (tests).
    func settle() async {
        while true {
            if let task = running.values.first {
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
