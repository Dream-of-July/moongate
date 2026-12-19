import Foundation

/// Before translation, a line of one or two words that a short pause cut off is read with
/// the line it belongs to.
///
/// Recognition (and a platform's automatic captions) cut a line at every pause, so a clause
/// can start with a line of its own: "in" (0.7 s), then "weapons of mass destruction, right?".
/// Translated line by line, the one word has to carry its clause, which the model then writes
/// into it or into the line before: the Chinese runs ahead of what is said and is gone before
/// it can be read. Merged first, the clause is one line and the translation has nothing to move.
///
/// - A fragment that does not end a sentence ("in", "the", "Um,", "2005,") starts the next line.
/// - One that ends a sentence ("surprised.") closes the line before, when that line is still open.
/// - A line of its own ("Exactly." after a full stop) stays as it is.
///
/// Only for text written with spaces between words (the caller leaves Chinese, Japanese and
/// Korean, which have their own pass, and song lyrics, whose lines are kept as they are). Times
/// never change: a merged line runs from the first part's start to the last part's end.
enum StrandedWords {
    /// At most this many words make a fragment.
    static let maxWords = 2
    /// A pause longer than this between a fragment and its neighbour keeps them apart.
    static let maxGapSeconds = 1.0
    /// A merged line is never longer than a line is read in.
    static let maxMergedSeconds = SubtitleTimingPlanner.normalReadableCueSeconds

    static func merge(_ cues: [SubtitleCue], preserving preservedPositions: Set<Int> = []) -> [SubtitleCue] {
        guard cues.count >= 2 else { return cues }
        struct Line {
            var start: String
            var end: String
            var startSeconds: Double
            var endSeconds: Double
            var text: String
            var fragments: [SubtitleCueSourceFragment]
            var merged: Bool
            var preservesWindow: Bool
        }
        var lines: [Line] = []
        lines.reserveCapacity(cues.count)
        for (position, cue) in cues.enumerated() {
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else {
                return cues
            }
            lines.append(Line(
                start: cue.start, end: cue.end, startSeconds: start, endSeconds: end,
                text: cue.text, fragments: cue.sourceFragments, merged: false,
                preservesWindow: preservedPositions.contains(position)
            ))
        }

        func joined(_ first: Line, _ second: Line) -> Line {
            Line(
                start: first.start,
                end: second.end,
                startSeconds: first.startSeconds,
                endSeconds: max(first.endSeconds, second.endSeconds),
                text: first.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    + " " + second.text.trimmingCharacters(in: .whitespacesAndNewlines),
                // Word times are kept only when both parts have them.
                fragments: first.fragments.isEmpty || second.fragments.isEmpty
                    ? [] : first.fragments + second.fragments,
                merged: true,
                preservesWindow: false
            )
        }
        func fits(_ first: Line, _ second: Line) -> Bool {
            guard !first.preservesWindow, !second.preservesWindow else { return false }
            let gap = second.startSeconds - first.endSeconds
            return gap >= -0.001
                && gap <= maxGapSeconds
                && max(first.endSeconds, second.endSeconds) - first.startSeconds <= maxMergedSeconds
        }

        var output: [Line] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if isFragment(line.text) {
                let closes = endsSentence(line.text)
                if !closes, index + 1 < lines.count, fits(line, lines[index + 1]) {
                    // Into the next line; that line is looked at again, so a run of
                    // fragments ("so" "the") gathers into it.
                    lines[index + 1] = joined(line, lines[index + 1])
                    index += 1
                    continue
                }
                if let previous = output.last, !endsSentence(previous.text), fits(previous, line) {
                    output[output.count - 1] = joined(previous, line)
                    index += 1
                    continue
                }
            }
            output.append(line)
            index += 1
        }
        guard output.contains(where: \.merged) else { return cues }
        return output.enumerated().map { position, line in
            SubtitleCue(
                index: position + 1,
                start: line.start,
                end: line.end,
                text: line.text,
                sourceFragments: line.fragments
            )
        }
    }

    /// One or two words, and nothing in Chinese, Japanese or Korean.
    static func isFragment(_ text: String) -> Bool {
        guard !SubtitleTimingPlanner.containsCJKText(text) else { return false }
        let count = words(text)
        return count >= 1 && count <= maxWords
    }

    static func words(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace })
            .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
            .count
    }

    /// Ends with a full stop, a question or exclamation mark or an ellipsis, closing quotes
    /// and brackets aside.
    static func endsSentence(_ text: String) -> Bool {
        var trimmed = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let last = trimmed.last, "\"'”’)]】」』".contains(last) { trimmed = trimmed.dropLast() }
        guard let last = trimmed.last else { return false }
        return ".?!…。？！".contains(last)
    }
}
