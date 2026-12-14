import Foundation
import MoongateMobileCore

extension SubtitleDocument {
    /// Built by the translator from the arrays it has just written to the SRT.
    /// `translatedLines[i].usedSourceFallback` marks a cue that kept its original.
    /// nil when a time cannot be read or the arrays disagree; the caller then
    /// simply writes no sidecar.
    /// - Parameter lyricsCorrections: by cue position, what a cue corrected from
    ///   the reference lyrics read before, and how closely it matched.
    static func fromTranslation(
        cues: [SubtitleCue],
        translatedLines: [(text: String, usedSourceFallback: Bool)],
        style: SubtitleStyle,
        targetLanguage: String?,
        lyricsReference: LyricsReference? = nil,
        lyricsCorrections: [Int: (recognized: String, confidence: Double)] = [:]
    ) -> SubtitleDocument? {
        guard !cues.isEmpty, cues.count == translatedLines.count else { return nil }
        var result: [Cue] = []
        result.reserveCapacity(cues.count)
        for (position, (cue, line)) in zip(cues, translatedLines).enumerated() {
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else {
                return nil
            }
            let correction = lyricsCorrections[position]
            result.append(Cue(
                start: start,
                end: end,
                original: cue.text,
                translation: line.usedSourceFallback ? nil : line.text,
                recognized: correction?.recognized,
                lyricsConfidence: correction.map { ($0.confidence * 1000).rounded() / 1000 }
            ))
        }
        return SubtitleDocument(
            targetLanguage: targetLanguage,
            style: style == .bilingual ? .bilingual : .translationOnly,
            cues: result,
            lyricsReference: lyricsReference
        )
    }
}

// MARK: - Loading with fallback

/// Where a loaded document came from. Older items have no sidecar, so the app
/// reads their SRT; only `.sidecar` is exact.
public enum SubtitleDocumentOrigin: String, Sendable, Equatable {
    case sidecar
    case translatedSubtitle
    case sourceSubtitle
}

public struct LoadedSubtitleDocument: Sendable, Equatable {
    public let document: SubtitleDocument
    public let origin: SubtitleDocumentOrigin
    public let url: URL

    public init(document: SubtitleDocument, origin: SubtitleDocumentOrigin, url: URL) {
        self.document = document
        self.origin = origin
        self.url = url
    }
}

extension SubtitleDocument {
    /// Loads the subtitle of one version: the sidecar when it is readable, else
    /// the translated SRT split per cue, else the source subtitle as original only.
    /// `resolve` maps an artifact to its file (nil when it is outside the library);
    /// `read` is injectable for tests.
    public static func load(
        for version: LibraryVersion,
        resolve: (LibraryArtifact) -> URL?,
        read: (URL) -> String? = SubtitleDocument.readText,
        modificationDate: (URL) -> Date? = SubtitleDocument.modificationDate
    ) -> LoadedSubtitleDocument? {
        func urls(_ role: LibraryArtifactRole) -> [URL] {
            version.artifacts.filter { $0.role == role }.compactMap { resolve($0) }
        }
        // A reprocess copies the previous version's subtitles into the new
        // folder before it translates again, so a version re-translated to
        // another language lists the old target first. Read the configured one.
        let preferredTarget = version.processing.configuration.targetLanguage
        return load(
            sidecars: orderedByTarget(
                urls(.subtitleDocument),
                preferredTarget: preferredTarget,
                fileName: translatedSubtitleName(forSidecarName:),
                modificationDate: modificationDate
            ),
            translatedSubtitles: orderedByTarget(
                urls(.translatedSubtitle),
                preferredTarget: preferredTarget,
                fileName: { $0 },
                modificationDate: modificationDate
            ),
            sourceSubtitles: urls(.sourceSubtitle),
            styleHint: version.processing.configuration.subtitleStyle.flatMap(Self.style(fromSubtitleStyle:)),
            read: read,
            modificationDate: modificationDate
        )
    }

    /// Same fallback over plain URLs, in the order given within each group.
    public static func load(
        sidecars: [URL],
        translatedSubtitles: [URL],
        sourceSubtitles: [URL],
        styleHint: Style? = nil,
        read: (URL) -> String? = SubtitleDocument.readText,
        modificationDate: (URL) -> Date? = SubtitleDocument.modificationDate
    ) -> LoadedSubtitleDocument? {
        for url in usableSidecars(sidecars, translatedSubtitles: translatedSubtitles, modificationDate: modificationDate) {
            if let text = read(url), let document = decode(Data(text.utf8)) {
                return LoadedSubtitleDocument(document: document, origin: .sidecar, url: url)
            }
        }
        // The source cues tell a kept multi-line original apart from
        // "translation over original" when the script cannot.
        var sourceCues: [Cue]?
        func keptOriginals() -> [Cue] {
            if let sourceCues { return sourceCues }
            var parsed: [Cue] = []
            for url in sourceSubtitles {
                if let text = read(url), let document = fromSourceSubtitle(text, fileName: url.lastPathComponent) {
                    parsed = document.cues
                    break
                }
            }
            sourceCues = parsed
            return parsed
        }
        for url in translatedSubtitles {
            if let text = read(url),
               let document = fromTranslatedSubtitle(
                   text,
                   fileName: url.lastPathComponent,
                   styleHint: styleHint,
                   sourceCues: keptOriginals()
               ) {
                return LoadedSubtitleDocument(document: document, origin: .translatedSubtitle, url: url)
            }
        }
        for url in sourceSubtitles {
            if let text = read(url), let document = fromSourceSubtitle(text, fileName: url.lastPathComponent) {
                return LoadedSubtitleDocument(document: document, origin: .sourceSubtitle, url: url)
            }
        }
        return nil
    }

    /// A sidecar is trusted only next to the SRT it was written with: when the
    /// version lists translated SRTs, an unpaired sidecar is ignored, and so is
    /// one older than its SRT (rewritten later by a build that writes no sidecar).
    static func usableSidecars(
        _ sidecars: [URL],
        translatedSubtitles: [URL],
        modificationDate: (URL) -> Date?
    ) -> [URL] {
        guard !translatedSubtitles.isEmpty else { return sidecars }
        let byPath = Dictionary(sidecars.map { ($0.standardizedFileURL.path, $0) }, uniquingKeysWith: { first, _ in first })
        return translatedSubtitles.compactMap { srt -> URL? in
            let expected = sidecarURL(forTranslatedSubtitle: srt).standardizedFileURL.path
            guard let sidecar = byPath[expected] else { return nil }
            if let sidecarDate = modificationDate(sidecar), let srtDate = modificationDate(srt),
               sidecarDate.addingTimeInterval(staleTolerance) < srtDate {
                return nil
            }
            return sidecar
        }
    }

    /// Files whose target language is `preferredTarget` first, then the newest
    /// first; the given order breaks ties. Without a preferred target only the
    /// date counts.
    static func orderedByTarget(
        _ urls: [URL],
        preferredTarget: String?,
        fileName: (String) -> String?,
        modificationDate: (URL) -> Date?
    ) -> [URL] {
        guard urls.count > 1 else { return urls }
        let preferred = preferredTarget.map(TranslationLanguage.normalizedScript)
        let keyed = urls.enumerated().map { index, url in
            let target = fileName(url.lastPathComponent).flatMap(targetLanguage(fromTranslatedFileName:))
            return (
                index: index,
                url: url,
                matches: preferred != nil && target == preferred,
                date: modificationDate(url) ?? .distantPast
            )
        }
        return keyed.sorted { lhs, rhs in
            if lhs.matches != rhs.matches { return lhs.matches }
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.index < rhs.index
        }.map(\.url)
    }

    /// "Talk.en.zh-Hans.subtitles.json" → "Talk.en.zh-Hans.srt".
    static func translatedSubtitleName(forSidecarName name: String) -> String? {
        guard isSidecarFileName(name) else { return nil }
        return String(name.dropLast(fileSuffix.count)) + ".srt"
    }

    /// The translator writes the sidecar right after the SRT; allow for coarse
    /// file-system timestamps.
    static let staleTolerance: TimeInterval = 2

    public static func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    public static func readText(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The stored `subtitleStyle` of a version ("bilingual" / "chineseOnly").
    public static func style(fromSubtitleStyle raw: String) -> Style? {
        switch SubtitleStyle(rawValue: raw) {
        case .bilingual: return .bilingual
        case .chineseOnly: return .translationOnly
        case nil: return nil
        }
    }

    /// Splits a translated SRT back into original and translation, per cue.
    /// The translator writes a one-line translation above the original, or the
    /// original alone (which may span lines) when it kept it:
    /// - one line: for a Chinese target, Chinese text is the translation and anything
    ///   else is an original the translator kept; for other targets the stored style
    ///   decides, and without it the line stays an original;
    /// - more lines: a cue that matches the source cue at the same start is a kept
    ///   original. Otherwise, for a Chinese target the leading Chinese lines are the
    ///   translation (or a first line repeating the rest, a term the repair step
    ///   kept), and a cue without them is a kept original; for other targets the
    ///   first line is the translation unless the stored style says translation
    ///   only, where a translation never has more than one line.
    public static func fromTranslatedSubtitle(
        _ raw: String,
        fileName: String,
        styleHint: Style? = nil,
        sourceCues: [Cue] = []
    ) -> SubtitleDocument? {
        let parsed = SubtitleFormats.parse(raw, fileName: fileName)
        guard !parsed.isEmpty else { return nil }
        let target = targetLanguage(fromTranslatedFileName: fileName)
        let chineseTarget = target.map { $0.hasPrefix("zh") } ?? false
        var sourceTexts: [Int: Set<String>] = [:]
        for cue in sourceCues {
            sourceTexts[millisecondKey(cue.start), default: []].insert(cue.original)
        }
        var cues: [Cue] = []
        cues.reserveCapacity(parsed.count)
        for cue in parsed {
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else { continue }
            let lines = cue.text.components(separatedBy: "\n")
            let split: (translation: String?, original: String)
            if lines.count == 1 {
                split = singleLine(lines[0], chineseTarget: chineseTarget, styleHint: styleHint)
            } else if sourceTexts[millisecondKey(start)]?.contains(cue.text) == true {
                split = (nil, cue.text)
            } else {
                split = multiLine(lines, chineseTarget: chineseTarget, styleHint: styleHint)
            }
            cues.append(Cue(start: start, end: end, original: split.original, translation: split.translation))
        }
        guard !cues.isEmpty else { return nil }
        let hasOriginalBesideTranslation = cues.contains { $0.translation != nil && !$0.original.isEmpty }
        let hasTranslation = cues.contains { $0.translation != nil }
        let style: Style = hasOriginalBesideTranslation ? .bilingual : (hasTranslation ? .translationOnly : .originalOnly)
        return SubtitleDocument(targetLanguage: target, style: style, cues: cues)
    }

    /// The source subtitle shown as original only.
    public static func fromSourceSubtitle(_ raw: String, fileName: String) -> SubtitleDocument? {
        let cues = SubtitleFormats.parse(raw, fileName: fileName).compactMap { cue -> Cue? in
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else { return nil }
            return Cue(start: start, end: end, original: cue.text)
        }
        guard !cues.isEmpty else { return nil }
        return SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: cues)
    }

    /// "Talk.en.zh-Hans.srt" → "zh-Hans"; nil when the name carries no target.
    static func targetLanguage(fromTranslatedFileName name: String) -> String? {
        guard TranslationLanguage.isTranslatedSubtitleFileName(name) else { return nil }
        let stem = String(name.dropLast(4))
        guard let code = stem.split(separator: ".").last else { return nil }
        return TranslationLanguage.normalizedScript(String(code))
    }

    private static func singleLine(
        _ line: String,
        chineseTarget: Bool,
        styleHint: Style?
    ) -> (translation: String?, original: String) {
        if chineseTarget {
            return SubtitleLayout.isSimplifiedChineseLine(line) ? (line, "") : (nil, line)
        }
        return styleHint == .translationOnly ? (line, "") : (nil, line)
    }

    private static func multiLine(
        _ lines: [String],
        chineseTarget: Bool,
        styleHint: Style?
    ) -> (translation: String?, original: String) {
        let joined = lines.joined(separator: "\n")
        let rest = lines.dropFirst().joined(separator: "\n")
        if chineseTarget {
            if lines[0] == rest { return (lines[0], rest) }
            let leading = lines.prefix(while: SubtitleLayout.isSimplifiedChineseLine)
            if leading.isEmpty { return (nil, joined) }
            if leading.count < lines.count {
                return (leading.joined(separator: "\n"), lines.dropFirst(leading.count).joined(separator: "\n"))
            }
            // All Chinese (a Chinese original under a Chinese translation).
            return lines.count == 2 ? (lines[0], lines[1]) : singleLine(joined, chineseTarget: true, styleHint: styleHint)
        }
        if styleHint == .translationOnly { return (nil, joined) }
        // The translator puts a one-line translation above the original.
        return (lines[0], rest)
    }

    private static func millisecondKey(_ seconds: Double) -> Int {
        Int((seconds * 1000).rounded())
    }
}
