import Foundation

/// Writing the person's corrections back to disk: the subtitle document keeps
/// both the produced text and the correction, and the subtitle file other
/// players read is rewritten for the corrected cues only.
///
/// The translator's own output is never touched by this: a file is only
/// rewritten after a correction is saved, and then only the blocks of the
/// cues that changed.
public enum SubtitleRevisionFiles {
    /// Which subtitle file the document belongs to.
    public enum Kind: String, Sendable, Equatable {
        /// `<stem>.<target>.srt`, written by the translator.
        case translated
        /// The source-language subtitle of a video without a translation.
        case source
    }

    public struct Paths: Sendable, Equatable {
        public let sidecar: URL
        /// The subtitle file to rewrite; nil when the document has none.
        public let subtitle: URL?
        public let kind: Kind
        /// No readable sidecar yet (an item from before M3, or one without a
        /// translation): the first save creates it.
        public let createsSidecar: Bool

        public init(sidecar: URL, subtitle: URL?, kind: Kind, createsSidecar: Bool) {
            self.sidecar = sidecar
            self.subtitle = subtitle
            self.kind = kind
            self.createsSidecar = createsSidecar
        }
    }

    /// Where a loaded document is saved. `translatedSubtitles` and
    /// `sourceSubtitles` are the version's subtitle files.
    public static func paths(
        for loaded: LoadedSubtitleDocument,
        translatedSubtitles: [URL],
        sourceSubtitles: [URL]
    ) -> Paths {
        switch loaded.origin {
        case .sidecar:
            let sidecar = loaded.url.standardizedFileURL
            func pairs(_ url: URL) -> Bool {
                SubtitleDocument.sidecarURL(forTranslatedSubtitle: url).standardizedFileURL == sidecar
            }
            if let translated = translatedSubtitles.first(where: pairs) {
                return Paths(sidecar: loaded.url, subtitle: translated, kind: .translated, createsSidecar: false)
            }
            if let source = sourceSubtitles.first(where: pairs) {
                return Paths(sidecar: loaded.url, subtitle: source, kind: .source, createsSidecar: false)
            }
            let kind: Kind = loaded.document.targetLanguage == nil && loaded.document.style == .originalOnly
                ? .source : .translated
            return Paths(sidecar: loaded.url, subtitle: nil, kind: kind, createsSidecar: false)
        case .translatedSubtitle:
            return Paths(
                sidecar: SubtitleDocument.sidecarURL(forTranslatedSubtitle: loaded.url),
                subtitle: loaded.url,
                kind: .translated,
                createsSidecar: true
            )
        case .sourceSubtitle:
            return Paths(
                sidecar: SubtitleDocument.sidecarURL(forTranslatedSubtitle: loaded.url),
                subtitle: loaded.url,
                kind: .source,
                createsSidecar: true
            )
        }
    }

    /// The text one cue has in the subtitle file, the way the translator
    /// writes it: the translation above the original for bilingual, the
    /// translation alone for translation only, the original for a cue the
    /// translator kept and for a source subtitle.
    public static func fileText(of cue: SubtitleDocument.Cue, style: SubtitleDocument.Style, kind: Kind) -> String {
        let original = cue.shownOriginal
        guard kind == .translated, let translation = cue.shownTranslation else { return original }
        switch style {
        case .translationOnly:
            return translation
        case .bilingual, .originalOnly:
            return original.isEmpty ? translation : translation + "\n" + original
        }
    }

    /// `raw` with the text of the cues at `changed` (document indices)
    /// replaced; every other block is kept as parsed. A cue is found by its
    /// start time (and, for equal starts, its order). Nil when a changed cue
    /// is not in the file, so nothing half-matched is written.
    public static func patchedSRT(
        _ raw: String,
        document: SubtitleDocument,
        changed: Set<Int>,
        kind: Kind
    ) -> String? {
        var parsed = SubtitleFormats.parseSRT(raw)
        guard !parsed.isEmpty else { return nil }
        var fileIndices: [Int: [Int]] = [:]
        for (index, cue) in parsed.enumerated() {
            guard let start = SubtitleFormats.seconds(fromSRTTime: cue.start) else { continue }
            fileIndices[milliseconds(start), default: []].append(index)
        }
        var seen: [Int: Int] = [:]
        for (index, cue) in document.cues.enumerated() {
            let key = milliseconds(cue.start)
            let occurrence = seen[key, default: 0]
            seen[key] = occurrence + 1
            guard changed.contains(index) else { continue }
            guard let candidates = fileIndices[key], occurrence < candidates.count else { return nil }
            let text = fileText(of: cue, style: document.style, kind: kind)
            guard !text.isEmpty else { return nil }
            parsed[candidates[occurrence]].text = text
        }
        return SubtitleFormats.serializeSRT(parsed)
    }

    public struct Outcome: Sendable, Equatable {
        public let paths: Paths
        /// The subtitle file now carries the corrections. False for a VTT
        /// (kept as downloaded, word timings and all) or a file whose cues
        /// could not be matched.
        public let rewroteSubtitle: Bool
    }

    /// Writes the subtitle file (for the `changed` cues), then the document.
    /// The document goes last, so it is never older than its file (the loader
    /// ignores a sidecar older than its SRT). When the document cannot be
    /// written the subtitle file is put back.
    public static func write(
        _ document: SubtitleDocument,
        changed: Set<Int>,
        to paths: Paths,
        read: (URL) -> Data? = { try? Data(contentsOf: $0) },
        write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) throws -> Outcome {
        var previous: (url: URL, data: Data)?
        var carries = false
        if let subtitle = paths.subtitle,
           subtitle.pathExtension.lowercased() == "srt",
           !changed.isEmpty,
           let data = read(subtitle),
           let raw = String(data: data, encoding: .utf8),
           let patched = patchedSRT(raw, document: document, changed: changed, kind: paths.kind) {
            carries = true
            if patched != raw {
                try write(Data(patched.utf8), subtitle)
                previous = (subtitle, data)
            }
        }
        do {
            try write(try document.encodedData(), paths.sidecar)
        } catch {
            if let previous { try? write(previous.data, previous.url) }
            throw error
        }
        return Outcome(paths: paths, rewroteSubtitle: carries)
    }

    private static func milliseconds(_ seconds: Double) -> Int {
        Int((seconds * 1000).rounded())
    }
}

// MARK: - The stale-burn mark

/// Whether a video with burned-in subtitles predates the corrections.
/// `LibraryVersion.subtitlesRevisedAt` records the last change; a burned video
/// (the download's or an export) made after it carries the corrections.
public enum SubtitleRevisionMark {
    /// When a burned video was made: its recorded date, else `fileDate`.
    public static func newestBurn(
        in version: LibraryVersion,
        fileDate: (LibraryArtifact) -> Date?
    ) -> Date? {
        version.artifacts
            .filter { $0.role == .renderedVideo || $0.role == .export }
            .compactMap { $0.modifiedAt ?? fileDate($0) ?? version.createdAt }
            .max()
    }

    public static func burnIsStale(
        _ version: LibraryVersion,
        fileDate: (LibraryArtifact) -> Date? = { _ in nil }
    ) -> Bool {
        guard let revised = version.subtitlesRevisedAt,
              let burn = newestBurn(in: version, fileDate: fileDate) else { return false }
        return burn < revised
    }

    /// The version's `subtitlesRevisedAt` after a save at `now`. With every
    /// cue back to what was produced, a burned video made before the first
    /// correction matches again, so the mark goes.
    public static func revisedAt(
        after document: SubtitleDocument,
        earliestBefore: Date?,
        version: LibraryVersion,
        now: Date,
        fileDate: (LibraryArtifact) -> Date? = { _ in nil }
    ) -> Date? {
        if document.hasRevisions { return now }
        guard let burn = newestBurn(in: version, fileDate: fileDate) else { return nil }
        if let earliestBefore, burn < earliestBefore { return nil }
        return now
    }
}
