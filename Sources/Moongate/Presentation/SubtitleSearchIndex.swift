import Foundation
import MoongateCore

/// Where one item's subtitle is read from: its latest version and the
/// library folder its files are relative to. `key` changes whenever the
/// version or its subtitle files change, so a cached read can be reused.
struct SubtitleSource: Sendable, Equatable {
    let itemID: UUID
    let version: LibraryVersion
    let root: URL
    let key: String

    static let subtitleRoles: Set<LibraryArtifactRole> = [.subtitleDocument, .translatedSubtitle, .sourceSubtitle]

    /// nil when the latest version lists no subtitle at all.
    init?(item: LibraryItem, root: URL) {
        guard let version = item.latestVersion else { return nil }
        let paths = version.artifacts
            .filter { Self.subtitleRoles.contains($0.role) }
            .map { "\($0.role.rawValue):\($0.relativePath)" }
        guard !paths.isEmpty else { return nil }
        itemID = item.id
        self.version = version
        self.root = root
        key = ([version.id.uuidString, version.processing.configuration.targetLanguage ?? ""] + paths)
            .joined(separator: "|")
    }

    /// Reads the files; call it off the main thread.
    func load() -> SubtitleDocument? {
        let root = root
        return SubtitleDocument.load(for: version, resolve: { LibraryFileLocation.url(for: $0, root: root) })?.document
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
@MainActor
final class SubtitleSearchIndex {
    private(set) var texts: [UUID: String] = [:]
    /// The key of what is read or being read, per item.
    private var keys: [UUID: String] = [:]
    private var running: [UUID: Task<Void, Never>] = [:]
    private let read: @Sendable (SubtitleSource) -> String?
    /// Called on the main actor after new text arrived.
    var onChange: (() -> Void)?

    init(read: @escaping @Sendable (SubtitleSource) -> String? = { $0.load()?.searchableText }) {
        self.read = read
    }

    /// Starts reading what is new or changed and forgets items that are gone.
    func prepare(_ sources: [SubtitleSource]) {
        let wanted = Set(sources.map(\.itemID))
        for id in keys.keys where !wanted.contains(id) {
            keys[id] = nil
            texts[id] = nil
        }
        let pending = sources.filter { keys[$0.itemID] != $0.key }
        guard !pending.isEmpty else { return }
        for source in pending { keys[source.itemID] = source.key }
        let read = read
        let batch = UUID()
        let task = Task { [weak self] in
            let results = await Task.detached(priority: .utility) {
                pending.map { (id: $0.itemID, key: $0.key, text: read($0)) }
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
        if changed { onChange?() }
    }

    /// Waits for every read started so far (tests).
    func settle() async {
        while let task = running.values.first {
            await task.value
        }
    }
}
