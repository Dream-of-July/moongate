#if os(macOS)
import Darwin
import Foundation

/// Read-only access to an already saved public-format summary. This is not a
/// generation, playback, capture, or export capability.
public struct SavedVideoSummary: Sendable {
    public let summary: VideoSummary
    public let document: SubtitleDocument
    private let root: Root
    private let evidence: [Parts: Observation]
    private let relationshipEdges: Set<RelationshipKey>

    private struct RelationshipKey: Hashable, Sendable {
        let from: Int
        let to: Int
        let label: String
        let cue: Int

        init?(_ edge: VideoSummary.Diagram.Edge) {
            guard let cue = edge.cue, edge.label.utf8.prefix(321).count <= 320 else { return nil }
            self.cue = cue
            from = edge.from
            to = edge.to
            label = edge.label
        }
    }

    public static func canOffer(_ version: LibraryVersion) -> Bool {
        version.processing.state == .completed && version.processing.stage == .complete &&
            version.artifacts.contains { $0.role == .subtitleDocument }
    }

    public static func open(_ version: LibraryVersion, root url: URL) -> Self? {
        guard canOffer(version), let root = Root(url) else { return nil }
        let records = version.artifacts.filter {
            $0.role == .subtitleDocument || $0.role == .translatedSubtitle || $0.role == .sourceSubtitle
        }
        guard records.count <= 16 else { return nil }
        var byID: [UUID: URL] = [:]
        var byURL: [URL: Parts] = [:]
        var typed: Set<URL> = []
        for record in records {
            guard let parts = Root.parts(record.relativePath), byID[record.id] == nil else { return nil }
            let url = root.url(for: parts)
            byID[record.id] = url
            byURL[url] = parts
            if record.role == .subtitleDocument { typed.insert(url) }
        }
        guard var evidence = root.observe(Set(byURL.values)) else { return nil }
        let inputs = evidence
        var unavailable = false
        // Use the stock configured-language / date / sidecar freshness order.
        // The saved-only reader does not parse a raw fallback or unlisted
        // correction. The full reader's existing behavior remains untouched.
        let selected = SubtitleDocument.load(for: version, resolve: { byID[$0.id] }, read: { url in
            guard typed.contains(url), let parts = byURL[url], let expected = inputs[parts],
                  expected.stamp != nil, !unavailable else { return nil }
            guard let data = root.read(parts, expected) else { unavailable = true; return nil }
            return String(data: data, encoding: .utf8)
        }, modificationDate: { url in
            byURL[url].flatMap { inputs[$0]?.stamp?.date }
        })
        guard !unavailable, let selected, selected.origin == .sidecar,
              !selected.document.cues.isEmpty, selected.document.cues.allSatisfy({
                  $0.start.isFinite && $0.start >= 0 && $0.end.isFinite && $0.end >= $0.start
              }),
              let track = byURL[selected.url], let trackEntry = inputs[track] else { return nil }
        let savedURL = IllustratedSummary.url(beside: selected.url)
        let output = Array(track.dropLast()) + [savedURL.lastPathComponent]
        guard root.url(for: output).path == savedURL.path,
              let summaryEntry = root.observe([output])?[output], summaryEntry.stamp != nil,
              summaryEntry.parents == trackEntry.parents, let raw = root.read(output, summaryEntry)
        else { return nil }
        // Same v1 container, but intentionally no image field or image decode.
        struct TextOnly: Decodable {
            let summary: VideoSummary
            private enum Keys: String, CodingKey { case summary, frames, schemaVersion }
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: Keys.self)
                guard !box.contains(.schemaVersion) else { throw IllustratedSummary.Failure.invalidFile }
                _ = try box.nestedUnkeyedContainer(forKey: .frames)
                summary = try box.decode(VideoSummary.self, forKey: .summary)
            }
        }
        guard let entry = try? JSONDecoder().decode(TextOnly.self, from: raw),
              let text = try? JSONEncoder().encode(entry.summary),
              let summary = try? VideoSummary.validated(text, against: selected.document) else { return nil }
        var checkedCues: [Int: Bool] = [:]
        var relationshipEdges = Set<RelationshipKey>()
        func register(_ edges: [VideoSummary.Diagram.Edge]) {
            for edge in edges {
                guard let key = RelationshipKey(edge) else { continue }
                let admissible = checkedCues[key.cue] ?? (Self.admittedEvidence(key.cue, in: selected.document) != nil)
                checkedCues[key.cue] = admissible
                if admissible { relationshipEdges.insert(key) }
            }
        }
        register(summary.diagram.edges)
        for section in summary.sections {
            guard !Task.isCancelled else { return nil }
            if let edges = section.chapter?.diagram?.edges { register(edges) }
        }
        evidence[output] = summaryEntry
        let reading = Self(summary: summary, document: selected.document, root: root, evidence: evidence,
                           relationshipEdges: relationshipEdges)
        return reading.isCurrent() ? reading : nil
    }

    public struct RelationshipEvidence: Equatable, Sendable {
        public let start: Double
        public let original: String
        public let translation: String?
    }

    /// An in-memory quote from the selected saved edition. Do not expose its
    /// text until the final synchronous metadata check has accepted it.
    public struct PreparedRelationshipEvidence: Sendable {
        private let saved: SavedVideoSummary
        private let candidate: RelationshipEvidence

        fileprivate init(saved: SavedVideoSummary, candidate: RelationshipEvidence) {
            self.saved = saved
            self.candidate = candidate
        }

        /// Call in the same turn as attaching the quote. No document bytes
        /// are read here. An external change after the check can still occur.
        @discardableResult
        public func publishIfCurrent(_ publish: (RelationshipEvidence) -> Void) -> Bool {
            guard saved.isCurrent() else { return false }
            publish(candidate)
            return true
        }
    }

    /// Cheap UI hint from the off-main open. This neither reads caption text
    /// on the main actor nor confers authority to display it.
    public func offersRelationshipEvidence(for edge: VideoSummary.Diagram.Edge) -> Bool {
        guard let key = RelationshipKey(edge) else { return false }
        return relationshipEdges.contains(key)
    }

    /// Prepare an edge on the worker using only this exact already-opened
    /// book. The caller must separately publish it at the final UI boundary.
    public func prepareRelationshipEvidence(for edge: VideoSummary.Diagram.Edge) -> PreparedRelationshipEvidence? {
        guard offersRelationshipEvidence(for: edge), let number = edge.cue,
              let candidate = Self.admittedEvidence(number, in: document), isCurrent() else { return nil }
        return .init(saved: self, candidate: candidate)
    }

    private static func admittedEvidence(_ number: Int, in document: SubtitleDocument) -> RelationshipEvidence? {
        guard let start = VideoSummary.timestamp(for: number, in: document), start < 3_155_760_000 else { return nil }
        let cue = document.cues[number - 1]
        let rawOriginal = cue.revision?.original ?? cue.original
        guard cue.end.isFinite, cue.end > start, withinByteBudget(rawOriginal),
              let original = evidenceLine(cue.shownOriginal) else { return nil }
        let rawTranslation = cue.revision?.translation ?? cue.translation
        let translation = rawTranslation.map(withinByteBudget) == true
            ? cue.shownTranslation.flatMap(evidenceLine) : nil
        return .init(start: start, original: original, translation: translation == original ? nil : translation)
    }

    private static func withinByteBudget(_ value: String) -> Bool {
        // Check raw bytes before caption cleanup, whitespace, or grapheme
        // processing: a single combining cluster can contain megabytes.
        value.utf8.prefix(4_801).count <= 4_800
    }

    private static func evidenceLine(_ value: String) -> String? {
        guard value.count <= 1_200 else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : value
    }

    /// Bounded metadata check for the currently open reader; no lookup of a
    /// new edition or body read. Replacement revokes even when bytes match.
    public func isCurrent() -> Bool {
        !Task.isCancelled && root.observe(Set(evidence.keys), sumLimit: 80 * 1024 * 1024) == evidence
    }

    private typealias Parts = [String]
    private static let fileLimit = 32 * 1024 * 1024
    private static let dirFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let fileFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

    private struct Identity: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        init(_ value: stat) { dev = value.st_dev; ino = value.st_ino }
    }

    private struct Stamp: Equatable, Sendable {
        let identity: Identity
        let size: Int
        let times: [Int]
        init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_mode & 0o022 == 0, info.st_nlink == 1,
                  info.st_flags & UInt32(SF_DATALESS) == 0,
                  (0...Int64(fileLimit)).contains(info.st_size) else { return nil }
            identity = Identity(info)
            size = Int(info.st_size)
            times = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
        var date: Date { Date(timeIntervalSince1970: Double(times[0]) + Double(times[1]) / 1_000_000_000) }
    }

    private struct Observation: Equatable, Sendable {
        let parents: [Identity]
        let missingAt: Int?
        let stamp: Stamp?
    }

    private final class FD {
        let raw: Int32
        init?(_ raw: Int32) { guard raw >= 0 else { return nil }; self.raw = raw }
        deinit { _ = close(raw) }
        var info: stat? { var s = stat(); return fstat(raw, &s) == 0 ? s : nil }
        var local: Bool {
            var volume = statfs()
            return fstatfs(raw, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
        }
        func child(_ name: String, flags: Int32) -> FD? {
            FD(name.withCString { openat(raw, $0, flags) })
        }
        func named(_ name: String) -> (stat?, Bool) {
            var s = stat()
            let result = name.withCString { fstatat(raw, $0, &s, AT_SYMLINK_NOFOLLOW) }
            return result == 0 ? (s, false) : (nil, errno == ENOENT)
        }
    }

    private struct Root: Sendable {
        let path: String
        private let anchors: [Identity]

        init?(_ url: URL) {
            guard !Task.isCancelled, url.isFileURL, (url.host ?? "").isEmpty, url.path.hasPrefix("/"),
                  let entry = Self.walk(url.path) else { return nil }
            path = url.path
            anchors = entry.1
        }

        static func parts(_ path: String, max: Int = 16) -> Parts? {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty, parts.count <= max, parts.allSatisfy({
                !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 && !$0.utf8.contains(0)
            }) else { return nil }
            return parts
        }

        func url(for relative: Parts) -> URL {
            URL(fileURLWithPath: path + "/" + relative.joined(separator: "/"), isDirectory: false)
        }

        private static func directory(_ info: stat?, owned: Bool) -> Identity? {
            guard let info, info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0,
                  !owned || (info.st_uid == getuid() && info.st_mode & 0o022 == 0) else { return nil }
            return Identity(info)
        }

        private static func walk(_ path: String) -> (FD, [Identity])? {
            guard let names = parts(String(path.dropFirst()), max: 24),
                  var fd = FD(Darwin.open("/", dirFlags)), fd.local,
                  let first = directory(fd.info, owned: false) else { return nil }
            var seen = [first]
            for (i, name) in names.enumerated() {
                let owned = i == names.count - 1
                guard !Task.isCancelled, let id = directory(fd.named(name).0, owned: owned),
                      let next = fd.child(name, flags: dirFlags), next.local, directory(next.info, owned: owned) == id
                else { return nil }
                fd = next
                seen.append(id)
            }
            return (fd, seen)
        }

        private func locate(_ relative: Parts) -> (FD, Observation)? {
            guard Self.parts(relative.joined(separator: "/")) == relative,
                  let (base, live) = Self.walk(path), live == anchors, let leaf = relative.last else { return nil }
            var fd = base
            var parents: [Identity] = []
            for (i, name) in relative.dropLast().enumerated() {
                let (info, missing) = fd.named(name)
                if missing { return (fd, .init(parents: parents, missingAt: i, stamp: nil)) }
                guard !Task.isCancelled, let id = Self.directory(info, owned: true),
                      let next = fd.child(name, flags: dirFlags), next.local, Self.directory(next.info, owned: true) == id
                else { return nil }
                fd = next
                parents.append(id)
            }
            let (info, missing) = fd.named(leaf)
            if missing { return (fd, .init(parents: parents, missingAt: relative.count - 1, stamp: nil)) }
            guard !Task.isCancelled, let stamp = info.flatMap(Stamp.init),
                  let file = fd.child(leaf, flags: fileFlags), file.local, file.info.flatMap(Stamp.init) == stamp,
                  fd.named(leaf).0.flatMap(Stamp.init) == stamp else { return nil }
            return (fd, .init(parents: parents, missingAt: nil, stamp: stamp))
        }

        func observe(_ leaves: Set<Parts>, sumLimit: Int = 48 * 1024 * 1024) -> [Parts: Observation]? {
            guard !leaves.isEmpty, leaves.count <= 17 else { return nil }
            var result: [Parts: Observation] = [:]
            var bytes = 0
            for leaf in leaves {
                guard let (_, found) = locate(leaf) else { return nil }
                bytes += found.stamp?.size ?? 0
                guard bytes <= sumLimit else { return nil }
                result[leaf] = found
            }
            return !Task.isCancelled && Self.walk(path)?.1 == anchors ? result : nil
        }

        func read(_ parts: Parts, _ expected: Observation) -> Data? {
            guard let (fd, found) = locate(parts), found == expected, let stamp = found.stamp,
                  let last = parts.last, let file = fd.child(last, flags: fileFlags), file.local,
                  file.info.flatMap(Stamp.init) == stamp, locate(parts)?.1 == expected else { return nil }
            var data = Data(count: stamp.size)
            var position = 0
            while position < stamp.size {
                guard !Task.isCancelled else { return nil }
                let got = data.withUnsafeMutableBytes {
                    pread(file.raw, $0.baseAddress?.advanced(by: position), stamp.size - position, off_t(position))
                }
                if got < 0 && errno == EINTR { continue }
                guard got > 0, got <= stamp.size - position else { return nil }
                position += got
            }
            guard !Task.isCancelled, file.local, file.info.flatMap(Stamp.init) == stamp,
                  locate(parts)?.1 == expected else { return nil }
            return data
        }
    }
}
#endif
