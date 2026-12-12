import Foundation

/// Offline measuring tools behind `moongate-cli readability-report` and
/// `readability-pass`: count the cues a viewer cannot read in time, and run the
/// readability pass on an already translated SRT, so before/after can be
/// compared on real outputs without translating again.
public enum SubtitleReadabilityReport {
    public struct WorstCue: Codable, Sendable, Equatable {
        public let index: Int
        public let start: Double
        public let duration: Double
        public let cps: Double
        public let text: String
    }

    public struct Summary: Codable, Sendable, Equatable {
        public let cueCount: Int
        /// Cues shown for less than 0.7 s.
        public let shortDurationCount: Int
        /// Cues whose reading text has at most two visible characters.
        public let tinyTextCount: Int
        public let punctuationOnlyCount: Int
        public let above11CpsCount: Int
        public let above14CpsCount: Int
        /// The ten fastest cues, fastest first.
        public let worst: [WorstCue]

        public func jsonString() -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else {
                return "{}"
            }
            return text
        }
    }

    static let shortDurationSeconds = 0.7
    static let tinyTextVisibleCount = 2
    static let worstCount = 10
    static let textPrefixLength = 40

    /// Splits each SRT cue into translation and source. With `bilingual` the
    /// first text line is the translation and the rest is the source; a cue with
    /// a single line is one whose translation fell back to the source. Without
    /// it the whole text is the translation. Cues with an unreadable timestamp
    /// are skipped.
    public static func cues(fromSRT raw: String, bilingual: Bool) -> [(index: Int, cue: SubtitleReadabilityPass.Cue)] {
        parseSRT(raw).compactMap { parsed in
            guard let start = srtTimeToSeconds(parsed.start), let end = srtTimeToSeconds(parsed.end) else {
                return nil
            }
            var source = ""
            var translation: String? = parsed.text
            if bilingual {
                let lines = parsed.text.components(separatedBy: "\n")
                if lines.count >= 2 {
                    translation = lines[0]
                    source = lines.dropFirst().joined(separator: "\n")
                } else {
                    translation = nil
                    source = parsed.text
                }
            }
            return (parsed.index, SubtitleReadabilityPass.Cue(
                startMilliseconds: SubtitleReadabilityPass.milliseconds(start),
                endMilliseconds: SubtitleReadabilityPass.milliseconds(end),
                source: source,
                translation: translation
            ))
        }
    }

    public static func summarize(srt raw: String, bilingual: Bool) -> Summary {
        let entries = cues(fromSRT: raw, bilingual: bilingual)
        var shortDuration = 0
        var tinyText = 0
        var punctuationOnly = 0
        var above11 = 0
        var above14 = 0
        var measured: [WorstCue] = []
        measured.reserveCapacity(entries.count)
        for entry in entries {
            let cue = entry.cue
            let text = SubtitleReadabilityPass.readingText(of: cue)
            let visible = SubtitleReadabilityPass.visibleCount(text)
            let milliseconds = max(0, cue.endMilliseconds - cue.startMilliseconds)
            let duration = Double(milliseconds) / 1000
            // A zero-length cue is measured as if it lasted one millisecond.
            let cps = Double(visible) * 1000 / Double(max(milliseconds, 1))
            if duration < shortDurationSeconds { shortDuration += 1 }
            if visible <= tinyTextVisibleCount { tinyText += 1 }
            if SubtitleReadabilityPass.isPunctuationOnly(cue) { punctuationOnly += 1 }
            if cps > 11 { above11 += 1 }
            if cps > 14 { above14 += 1 }
            measured.append(WorstCue(
                index: entry.index,
                start: Double(cue.startMilliseconds) / 1000,
                duration: duration,
                cps: (cps * 100).rounded() / 100,
                text: String(text.replacingOccurrences(of: "\n", with: " / ").prefix(textPrefixLength))
            ))
        }
        let worst = measured.enumerated()
            .sorted { $0.element.cps != $1.element.cps ? $0.element.cps > $1.element.cps : $0.offset < $1.offset }
            .prefix(worstCount)
            .map(\.element)
        return Summary(
            cueCount: entries.count,
            shortDurationCount: shortDuration,
            tinyTextCount: tinyText,
            punctuationOnlyCount: punctuationOnly,
            above11CpsCount: above11,
            above14CpsCount: above14,
            worst: Array(worst)
        )
    }

    /// Runs the readability pass on a translated SRT and returns the new SRT text.
    public static func applyPass(
        toSRT raw: String,
        targetLanguage: String?,
        bilingual: Bool,
        keepsLineStructure: Bool = false
    ) -> String {
        let input = cues(fromSRT: raw, bilingual: bilingual).map(\.cue)
        let result = SubtitleReadabilityPass.apply(
            input,
            targetLanguage: targetLanguage,
            keepsLineStructure: keepsLineStructure
        )
        let output = result.enumerated().map { position, cue -> SubtitleCue in
            let text: String
            if let translation = cue.translation {
                text = bilingual && !cue.source.isEmpty ? translation + "\n" + cue.source : translation
            } else {
                text = cue.source
            }
            return SubtitleCue(
                index: position + 1,
                start: secondsToSRTTime(Double(cue.startMilliseconds) / 1000),
                end: secondsToSRTTime(Double(cue.endMilliseconds) / 1000),
                text: text
            )
        }
        return serializeSRT(output)
    }
}
