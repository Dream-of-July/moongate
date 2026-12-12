import Foundation
import MoongateMobileCore

extension SubtitleDocument {
    /// Built by the translator from the arrays it has just written to the SRT.
    /// `translatedLines[i].usedSourceFallback` marks a cue that kept its original.
    /// nil when a time cannot be read or the arrays disagree; the caller then
    /// simply writes no sidecar.
    static func fromTranslation(
        cues: [SubtitleCue],
        translatedLines: [(text: String, usedSourceFallback: Bool)],
        style: SubtitleStyle,
        targetLanguage: String?
    ) -> SubtitleDocument? {
        guard !cues.isEmpty, cues.count == translatedLines.count else { return nil }
        var result: [Cue] = []
        result.reserveCapacity(cues.count)
        for (cue, line) in zip(cues, translatedLines) {
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else {
                return nil
            }
            result.append(Cue(
                start: start,
                end: end,
                original: cue.text,
                translation: line.usedSourceFallback ? nil : line.text
            ))
        }
        return SubtitleDocument(
            targetLanguage: targetLanguage,
            style: style == .bilingual ? .bilingual : .translationOnly,
            cues: result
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
        return load(
            sidecars: urls(.subtitleDocument),
            translatedSubtitles: urls(.translatedSubtitle),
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
        for url in translatedSubtitles {
            if let text = read(url),
               let document = fromTranslatedSubtitle(text, fileName: url.lastPathComponent, styleHint: styleHint) {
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

    /// Splits a translated SRT back into original and translation, per cue:
    /// - two lines: translation on top, original below (how the translator writes it);
    /// - more lines: the leading Chinese lines are the translation when the rest is not;
    /// - one line: for a Chinese target, Chinese text is the translation and anything
    ///   else is an original the translator kept; for other targets the stored style
    ///   decides, and without it the line stays an original.
    public static func fromTranslatedSubtitle(
        _ raw: String,
        fileName: String,
        styleHint: Style? = nil
    ) -> SubtitleDocument? {
        let parsed = SubtitleFormats.parse(raw, fileName: fileName)
        guard !parsed.isEmpty else { return nil }
        let target = targetLanguage(fromTranslatedFileName: fileName)
        let chineseTarget = target.map { $0.hasPrefix("zh") } ?? false
        var cues: [Cue] = []
        cues.reserveCapacity(parsed.count)
        for cue in parsed {
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else { continue }
            let lines = cue.text.components(separatedBy: "\n")
            let split: (translation: String?, original: String)
            switch lines.count {
            case 2:
                split = (lines[0], lines[1])
            case 1:
                split = singleLine(lines[0], chineseTarget: chineseTarget, styleHint: styleHint)
            default:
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
        if chineseTarget {
            let leading = lines.prefix(while: SubtitleLayout.isSimplifiedChineseLine)
            if !leading.isEmpty, leading.count < lines.count {
                return (leading.joined(separator: "\n"), lines.dropFirst(leading.count).joined(separator: "\n"))
            }
        } else if styleHint != .translationOnly {
            // The translator puts a one-line translation above the original.
            return (lines[0], lines.dropFirst().joined(separator: "\n"))
        }
        let joined = lines.joined(separator: "\n")
        return singleLine(joined, chineseTarget: chineseTarget, styleHint: styleHint)
    }
}
