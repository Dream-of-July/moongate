import Foundation

/// Pairs a video's own target-language subtitle with its source-language subtitle, so the
/// two can be shown as one bilingual subtitle without translating anything.
///
/// The target timeline is the master: every target cue keeps its own times and text.
/// Each source cue joins the one target cue it overlaps most in time (several source cues
/// may join one target cue). A source cue that overlaps no target cue by at least
/// `minimumOverlapShare` of the shorter cue's length joins none.
///
/// Pure and deterministic: no files, no model.
public enum PlatformTranslationPairing {
    /// Both shares must reach this for a bilingual result.
    public static let minimumCoverage = 0.9
    /// How much of the shorter cue the overlap must cover for a source cue to join.
    public static let minimumOverlapShare = 0.3

    public struct Result: Sendable {
        /// The target timeline; each cue's text is its joined source text ("" without one).
        public let cues: [SubtitleCue]
        /// The target text of each cue, in the same order.
        public let translatedLines: [String]
        /// Share of target cues that got at least one source line. A target cue that only
        /// describes a sound ("（轻柔的音乐）") and got none is not counted.
        public let targetCoverage: Double
        /// Share of source cues that joined a target cue.
        public let sourceCoverage: Double

        /// Both shares are high enough to show the two together.
        public var passesGate: Bool {
            targetCoverage >= PlatformTranslationPairing.minimumCoverage
                && sourceCoverage >= PlatformTranslationPairing.minimumCoverage
        }
    }

    /// A whole cue in brackets: a description of a sound or music, not speech.
    static func isSoundDescription(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, let last = trimmed.last, trimmed.count >= 2 else { return false }
        let pairs: [Character: Set<Character>] = [
            "(": [")"], "（": ["）"], "[": ["]"], "【": ["】"], "♪": ["♪"],
        ]
        return pairs[first]?.contains(last) == true
    }

    public static func pair(source: [SubtitleCue], target: [SubtitleCue]) -> Result {
        struct Timed { let start: Double; let end: Double; let text: String }
        func timed(_ cues: [SubtitleCue]) -> [Timed?] {
            cues.map { cue in
                guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else { return nil }
                return Timed(start: start, end: max(end, start), text: cue.text)
            }
        }
        let sources = timed(source)
        let targets = timed(target)

        var joined = Array(repeating: [String](), count: target.count)
        var assignedSources = 0
        var countedSources = 0
        for case let s? in sources {
            countedSources += 1
            var best: (index: Int, overlap: Double)?
            for (index, t) in targets.enumerated() {
                guard let t else { continue }
                let overlap = min(s.end, t.end) - max(s.start, t.start)
                guard overlap > 0 else { continue }
                let shorter = max(min(s.end - s.start, t.end - t.start), 0.001)
                guard overlap >= shorter * minimumOverlapShare else { continue }
                if best == nil || overlap > best!.overlap { best = (index, overlap) }
            }
            guard let best else { continue }
            let line = s.text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !line.isEmpty else { continue }
            joined[best.index].append(line)
            assignedSources += 1
        }

        var cues: [SubtitleCue] = []
        var translatedLines: [String] = []
        cues.reserveCapacity(target.count)
        translatedLines.reserveCapacity(target.count)
        var coveredTargets = 0
        var countedTargets = 0
        for (index, cue) in target.enumerated() {
            // A sound the target describes on its own ("（轻柔的音乐）") needs no original line.
            let counted = targets[index] != nil && (!joined[index].isEmpty || !isSoundDescription(cue.text))
            if counted { countedTargets += 1 }
            if !joined[index].isEmpty { coveredTargets += 1 }
            cues.append(SubtitleCue(
                index: index + 1,
                start: cue.start,
                end: cue.end,
                text: joined[index].joined(separator: " ")
            ))
            translatedLines.append(cue.text)
        }
        return Result(
            cues: cues,
            translatedLines: translatedLines,
            targetCoverage: countedTargets == 0 ? 0 : Double(coveredTargets) / Double(countedTargets),
            sourceCoverage: countedSources == 0 ? 0 : Double(assignedSources) / Double(countedSources)
        )
    }
}
