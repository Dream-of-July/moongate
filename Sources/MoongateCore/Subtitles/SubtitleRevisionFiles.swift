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

    public enum WriteFailure: Error, Equatable {
        /// The SRT paired with the selected sidecar no longer describes it.
        case pairedSubtitleChanged
    }

    /// Writes the subtitle file (for the `changed` cues), then the document.
    /// The document goes last, so it is never older than its file (the loader
    /// ignores a sidecar older than its SRT). When the document cannot be
    /// written the subtitle file is put back, bytes and date: a newer date
    /// would make the loader set the existing document aside as stale.
    public static func write(
        _ document: SubtitleDocument,
        changed: Set<Int>,
        to paths: Paths,
        read: (URL) -> Data? = { try? Data(contentsOf: $0) },
        write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) },
        modificationDate: (URL) -> Date? = SubtitleDocument.modificationDate,
        setModificationDate: (Date, URL) throws -> Void = { date, url in
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        },
        requirePairedSRTToDescribe displayedSidecar: SubtitleDocument? = nil
    ) throws -> Outcome {
        var previous: (url: URL, data: Data, date: Date?)?
        var carries = false
        if let subtitle = paths.subtitle, subtitle.pathExtension.lowercased() == "srt", !changed.isEmpty {
            let data = read(subtitle)
            let raw = data.flatMap { String(data: $0, encoding: .utf8) }
            // A still-readable sidecar may outlive a different SRT with the
            // same cue positions. Check the exact bytes we would rewrite,
            // before modifying either file, not just the resolver or mtime.
            if let displayedSidecar {
                guard let raw, describes(displayedSidecar, file: raw, fileName: subtitle.lastPathComponent, kind: paths.kind)
                else { throw WriteFailure.pairedSubtitleChanged }
            }
            if let data, let raw, let patched = patchedSRT(raw, document: document, changed: changed, kind: paths.kind) {
                carries = true
                if patched != raw {
                    let date = modificationDate(subtitle)
                    try write(Data(patched.utf8), subtitle)
                    previous = (subtitle, data, date)
                }
            }
        }
        do {
            try write(try document.encodedData(), paths.sidecar)
        } catch {
            if let previous, (try? write(previous.data, previous.url)) != nil, let date = previous.date {
                try? setModificationDate(date, previous.url)
            }
            throw error
        }
        return Outcome(paths: paths, rewroteSubtitle: carries)
    }

    // MARK: - A document beside the file the loader read

    /// The loaded document, or the document saved beside its file when the
    /// loader passed it over: not listed yet (the library record failed after
    /// a save) or dated before its file (a put-back). It is used only when it
    /// still describes that file cue for cue (each cue showing either its
    /// correction or what was produced), so a document the file has outgrown
    /// stays set aside. Without this, the next save would take corrected text
    /// from the file as if it were produced and overwrite the document.
    public static func adoptingSidecar(
        _ loaded: LoadedSubtitleDocument,
        read: (URL) -> String? = SubtitleDocument.readText
    ) -> LoadedSubtitleDocument {
        guard loaded.origin != .sidecar else { return loaded }
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: loaded.url)
        guard let text = read(sidecar),
              let document = SubtitleDocument.decode(Data(text.utf8)),
              let raw = read(loaded.url),
              describes(document, file: raw, fileName: loaded.url.lastPathComponent,
                        kind: loaded.origin == .sourceSubtitle ? .source : .translated) else { return loaded }
        return LoadedSubtitleDocument(document: document, origin: .sidecar, url: sidecar)
    }

    /// Loads a version's subtitle as `SubtitleDocument.load` does, then
    /// `adoptingSidecar`.
    public static func load(
        for version: LibraryVersion,
        resolve: (LibraryArtifact) -> URL?,
        read: (URL) -> String? = SubtitleDocument.readText
    ) -> LoadedSubtitleDocument? {
        SubtitleDocument.load(for: version, resolve: resolve, read: read).map { adoptingSidecar($0, read: read) }
    }

    /// Whether every cue of `file` has the times of the document's cue at the
    /// same place and shows that cue's corrected or produced text.
    static func describes(_ document: SubtitleDocument, file raw: String, fileName: String, kind: Kind) -> Bool {
        let parsed = SubtitleFormats.parse(raw, fileName: fileName)
        guard !parsed.isEmpty, parsed.count == document.cues.count else { return false }
        for (fileCue, cue) in zip(parsed, document.cues) {
            guard let start = SubtitleFormats.seconds(fromSRTTime: fileCue.start),
                  let end = SubtitleFormats.seconds(fromSRTTime: fileCue.end),
                  milliseconds(start) == milliseconds(cue.start),
                  milliseconds(end) == milliseconds(cue.end) else { return false }
            var produced = cue
            produced.revision = nil
            let text = fileCue.text
            guard text == fileText(of: cue, style: document.style, kind: kind)
                || text == fileText(of: produced, style: document.style, kind: kind) else { return false }
        }
        return true
    }

    // MARK: - Burning the corrections

    /// The SRT text to burn instead of `subtitle` so the picture carries the
    /// corrections; nil when there are none or the file already has them.
    /// An SRT keeps its own layout with the corrected cues patched in; a file
    /// that cannot be patched (a downloaded VTT, cues that do not line up) is
    /// written from the document.
    public static func burnText(
        for document: SubtitleDocument,
        subtitle: URL,
        kind: Kind,
        read: (URL) -> String? = SubtitleDocument.readText
    ) -> String? {
        guard document.hasRevisions else { return nil }
        let changed = Set(document.cues.indices.filter { document.cues[$0].revision != nil })
        if subtitle.pathExtension.lowercased() == "srt",
           let raw = read(subtitle),
           let patched = patchedSRT(raw, document: document, changed: changed, kind: kind) {
            return patched == raw ? nil : patched
        }
        let content: SubtitleExport.Content
        switch (kind, document.style) {
        case (.source, _): content = .original
        case (.translated, .translationOnly): content = .translation
        case (.translated, _): content = .bilingual
        }
        let text = SubtitleExport.srt(document, content: content)
        return text.isEmpty ? nil : text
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

    /// `item` after the on-screen text or the glosses of version `versionID`
    /// were edited at `now`: a burned video made before that no longer shows
    /// what the player shows, so it is marked the way a corrected subtitle
    /// marks it. The date never moves back. Nil when the version is gone.
    public static func recordingScreenTextEdit(
        in item: LibraryItem,
        versionID: UUID,
        at now: Date = Date()
    ) -> LibraryItem? {
        guard let index = item.versions.firstIndex(where: { $0.id == versionID }) else { return nil }
        var updated = item
        updated.versions[index].subtitlesRevisedAt = max(item.versions[index].subtitlesRevisedAt ?? now, now)
        return updated
    }

    /// `item` after the subtitle times of version `versionID` were put back on the
    /// video's clock at `now` (`LocalASRSubtitleClockRepair`): a burned video made
    /// before still shows the old times, so it is marked like a corrected subtitle.
    /// The date is kept apart too, so restoring every correction keeps the mark.
    public static func recordingRetiming(
        in item: LibraryItem,
        versionID: UUID,
        at now: Date = Date()
    ) -> LibraryItem? {
        guard var updated = recordingScreenTextEdit(in: item, versionID: versionID, at: now),
              let index = updated.versions.firstIndex(where: { $0.id == versionID }) else { return nil }
        updated.versions[index].subtitlesRetimedAt = max(updated.versions[index].subtitlesRetimedAt ?? now, now)
        return updated
    }

    /// The version's `subtitlesRevisedAt` after a save at `now`. With every
    /// cue back to what was produced, a burned video made before the first
    /// correction matches again, so the mark goes, unless the on-screen text
    /// or the glosses were edited after that video was made
    /// (`screenTextEditedAt`, see `ScreenTextEditSave.outstandingEditDate`):
    /// the picture still lacks that edit, and the mark stays at its date. The
    /// same holds for times put back on the video's clock after it was made
    /// (`LibraryVersion.subtitlesRetimedAt`).
    public static func revisedAt(
        after document: SubtitleDocument,
        earliestBefore: Date?,
        version: LibraryVersion,
        now: Date,
        screenTextEditedAt: Date? = nil,
        fileDate: (LibraryArtifact) -> Date? = { _ in nil }
    ) -> Date? {
        if document.hasRevisions { return now }
        guard let burn = newestBurn(in: version, fileDate: fileDate) else { return nil }
        if let earliestBefore, burn < earliestBefore {
            return [screenTextEditedAt, version.subtitlesRetimedAt].compactMap { $0 }.filter { burn < $0 }.max()
        }
        return now
    }
}
