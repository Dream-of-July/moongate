import Foundation

/// Subtitle files written from a `SubtitleDocument`.
public enum SubtitleExport {
    public enum Format: String, Sendable, CaseIterable {
        case srt, vtt, txt

        public var fileExtension: String { rawValue }
    }

    /// Which language goes into the file. Bilingual puts the translation on top,
    /// as the translator's SRT and the burned picture do.
    public enum Content: String, Sendable, CaseIterable {
        case original, translation, bilingual
    }

    /// The text of each cue for `content`; cues with nothing to show are left out.
    /// A cue without a translation shows its original, as the translated SRT does.
    /// A corrected cue is written as corrected.
    public static func lines(of cue: SubtitleDocument.Cue, content: Content) -> [String] {
        let original = cue.shownOriginal.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = cue.shownTranslation?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text: String
        switch content {
        case .original:
            text = original
        case .translation:
            text = translation ?? original
        case .bilingual:
            if let translation, !original.isEmpty {
                text = translation + "\n" + original
            } else {
                text = translation ?? original
            }
        }
        return text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// `document` with the term glosses of `screenText` in its translations,
    /// each term explained once by the plan the player and the burner use
    /// (`BurnOverlay`). Nil when no gloss can be shown, so the caller can tell
    /// there is nothing to offer. Only the returned copy carries the glosses:
    /// the document and the subtitle files stay as they are, and on-screen
    /// text is never part of a subtitle file.
    ///
    /// Whether a gloss fits is a matter of line length, so a layout is needed;
    /// a file has no picture and takes the usual 16:9 one.
    public static func glossed(
        _ document: SubtitleDocument,
        screenText: ScreenTextDocument?,
        layout: SubtitleLayout = SubtitleLayout(aspect: 16.0 / 9.0)
    ) -> SubtitleDocument? {
        guard let overlay = BurnOverlay.make(
            document: screenText,
            cues: BurnOverlay.cues(of: document),
            includeScreenText: false,
            includeGlosses: true
        ) else { return nil }
        let plan = overlay.resolved(layout: layout).glossPlan
        guard !plan.assignments.isEmpty else { return nil }
        var cues = document.cues
        for index in cues.indices {
            let key = SubtitleDocument.CueKey(index: index, start: cues[index].start)
            guard let text = plan.text(for: key) else { continue }
            if cues[index].revision?.translation != nil {
                cues[index].revision?.translation = text
            } else {
                cues[index].translation = text
            }
        }
        return SubtitleDocument(
            targetLanguage: document.targetLanguage,
            style: document.style,
            cues: cues,
            schemaVersion: document.schemaVersion
        )
    }

    public static func render(_ document: SubtitleDocument, format: Format, content: Content) -> String {
        switch format {
        case .srt: return srt(document, content: content)
        case .vtt: return vtt(document, content: content)
        case .txt: return txt(document, content: content)
        }
    }

    public static func srt(_ document: SubtitleDocument, content: Content) -> String {
        var index = 0
        let cues = document.cues.compactMap { cue -> SubtitleCue? in
            let text = lines(of: cue, content: content)
            guard !text.isEmpty else { return nil }
            index += 1
            return SubtitleCue(
                index: index,
                start: secondsToSRTTime(cue.start),
                end: secondsToSRTTime(cue.end),
                text: text.joined(separator: "\n")
            )
        }
        guard !cues.isEmpty else { return "" }
        return serializeSRT(cues)
    }

    public static func vtt(_ document: SubtitleDocument, content: Content) -> String {
        let blocks = document.cues.compactMap { cue -> String? in
            let text = lines(of: cue, content: content).map(escapeVTT)
            guard !text.isEmpty else { return nil }
            return "\(vttTime(cue.start)) --> \(vttTime(cue.end))\n" + text.joined(separator: "\n")
        }
        return "WEBVTT\n\n" + blocks.joined(separator: "\n\n") + (blocks.isEmpty ? "" : "\n")
    }

    /// Plain text: one line per cue; bilingual keeps each pair together and
    /// separates pairs with a blank line.
    public static func txt(_ document: SubtitleDocument, content: Content) -> String {
        let rows: [String] = document.cues.compactMap { cue in
            switch content {
            case .original, .translation:
                let text = lines(of: cue, content: content)
                return text.isEmpty ? nil : joinedForReading(text)
            case .bilingual:
                let translation = cue.shownTranslation.map { joinedForReading($0.components(separatedBy: "\n")) }
                let original = joinedForReading(cue.shownOriginal.components(separatedBy: "\n"))
                let pair = [translation, original.isEmpty ? nil : original].compactMap { $0 }
                    .filter { !$0.isEmpty }
                return pair.isEmpty ? nil : pair.joined(separator: "\n")
            }
        }
        guard !rows.isEmpty else { return "" }
        return rows.joined(separator: content == .bilingual ? "\n\n" : "\n") + "\n"
    }

    /// "00:01:02.500" (WebVTT always writes hours here for simplicity).
    static func vttTime(_ seconds: Double) -> String {
        secondsToSRTTime(seconds).replacingOccurrences(of: ",", with: ".")
    }

    static func escapeVTT(_ line: String) -> String {
        line.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Joins the lines of one cue into a sentence: no space between CJK characters,
    /// one space otherwise.
    static func joinedForReading(_ lines: [String]) -> String {
        let parts = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard var result = parts.first else { return "" }
        for part in parts.dropFirst() {
            let left = result.unicodeScalars.last.map(isWideScalar) ?? false
            let right = part.unicodeScalars.first.map(isWideScalar) ?? false
            result += (left && right) ? part : " " + part
        }
        return result
    }

    private static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        SubtitleLayout.isCJKScalar(scalar)
            || (0x3000...0x303F).contains(scalar.value) // CJK punctuation
            || (0xFF00...0xFFEF).contains(scalar.value) // full-width forms
    }
}
