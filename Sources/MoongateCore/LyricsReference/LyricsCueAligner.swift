import Foundation

/// One cue whose text was taken from the lyrics.
public struct LyricsCueCorrection: Sendable, Equatable, Codable {
    /// The cue's text before the correction.
    public let recognized: String
    /// The text it now has, from the lyrics.
    public let corrected: String
    /// The similarity of the cue to that place in the lyrics.
    public let confidence: Double
}

/// What the cue correction did to a list of cues.
public struct LyricsCueAlignmentResult: Sendable {
    /// The same cues, in the same order, with the same times; only some texts differ.
    public let cues: [SubtitleCue]
    /// By position in `cues`.
    public let corrections: [Int: LyricsCueCorrection]
    /// Cues on the path through the lyrics (corrected or not).
    public let matchedCueCount: Int
    /// Lyric lines no cue reached: what recognition did not hear. Never filled in.
    public let unmatchedLyricLineCount: Int
    /// The lyric lines each matched cue sits on, by position in `cues`.
    public let lyricLinesByCue: [Int: ClosedRange<Int>]
}

/// Corrects a cue's text from the lyrics only where the cue reads almost the same
/// as a place in them. Times never change, no cue is added, removed or merged, and
/// everything that does not match keeps the recognized text.
public struct LyricsCueAligner: Sendable {
    public let normalizer: any LyricsReadingNormalizing
    public let thresholds: LyricsReferenceThresholds

    public init(normalizer: any LyricsReadingNormalizing, thresholds: LyricsReferenceThresholds = .standard) {
        self.normalizer = normalizer
        self.thresholds = thresholds
    }

    public func align(cues: [SubtitleCue], reference: AcceptedLyricsReference) -> LyricsCueAlignmentResult {
        let language = reference.languageCode
        let lyrics = LyricsSequence(lines: reference.lines, languageCode: language, normalizer: normalizer)
        let cueReadings = cues.map { normalizer.reading(of: $0.text, languageCode: language) }
        let path = LyricsAligner.path(
            cueReadings: cueReadings.map(\.units),
            lyrics: lyrics,
            thresholds: thresholds
        )
        var lyricLinesByCue: [Int: ClosedRange<Int>] = [:]
        for match in path.matches { lyricLinesByCue[match.cueIndex] = match.firstLine...match.lastLine }
        let unmatchedLines = Set(lyrics.lines.indices).subtracting(path.distinctLines).count
        guard reference.tier == .strong else {
            return LyricsCueAlignmentResult(
                cues: cues, corrections: [:], matchedCueCount: path.matches.count,
                unmatchedLyricLineCount: unmatchedLines, lyricLinesByCue: lyricLinesByCue
            )
        }

        // The eligible cues in order, so "neighbour" means the next cue that takes part.
        let eligible = cueReadings.indices.filter { cueReadings[$0].count >= thresholds.eligibleCueUnits }
        let matchByCue = Dictionary(uniqueKeysWithValues: path.matches.map { ($0.cueIndex, $0) })
        func meetsDefault(_ match: LyricsCueMatch) -> Bool {
            match.cueUnits >= thresholds.correctionCueUnits
                && match.score >= thresholds.correctionScore
                && match.margin >= thresholds.correctionMargin
        }

        var output = cues
        var corrections: [Int: LyricsCueCorrection] = [:]
        for (position, cueIndex) in eligible.enumerated() {
            guard let match = matchByCue[cueIndex] else { continue }
            let reading = cueReadings[cueIndex]
            guard reading.count >= thresholds.correctionCueUnits, !reading.isDigitsOnly,
                  !Self.isDigitsAndPunctuation(cues[cueIndex].text) else { continue }
            var allowed = meetsDefault(match)
            if !allowed, match.score >= thresholds.anchoredCorrectionScore, match.margin >= thresholds.correctionMargin,
               position > 0, position + 1 < eligible.count,
               let left = matchByCue[eligible[position - 1]], let right = matchByCue[eligible[position + 1]],
               meetsDefault(left), meetsDefault(right),
               match.start - left.end <= thresholds.anchoredMaximumGap, match.start >= left.end - thresholds.anchoredMaximumGap,
               right.start - match.end <= thresholds.anchoredMaximumGap, right.start >= match.end - thresholds.anchoredMaximumGap {
                allowed = true
            }
            guard allowed,
                  let fragment = Self.lyricFragment(lyrics: lyrics, start: match.start, end: match.end) else { continue }
            let ratio = Double(fragment.units) / Double(reading.count)
            guard thresholds.correctionLengthRatio.contains(ratio),
                  fragment.units <= reading.count + thresholds.correctionMaximumExtraUnits else { continue }
            guard !Self.overwritesHeardLyricPhrase(
                cueUnits: reading.units,
                fragmentUnits: Array(lyrics.units[fragment.range]),
                lyricUnits: lyrics.units,
                phraseUnits: thresholds.protectedLyricPhraseUnits
            ) else { continue }
            let original = cues[cueIndex].text
            guard Self.surfaceKey(fragment.text) != Self.surfaceKey(original), !fragment.text.isEmpty else { continue }
            output[cueIndex] = SubtitleCue(
                index: cues[cueIndex].index,
                start: cues[cueIndex].start,
                end: cues[cueIndex].end,
                text: fragment.text,
                sourceFragments: cues[cueIndex].sourceFragments
            )
            corrections[cueIndex] = LyricsCueCorrection(recognized: original, corrected: fragment.text, confidence: match.score)
        }
        return LyricsCueAlignmentResult(
            cues: output,
            corrections: corrections,
            matchedCueCount: path.matches.count,
            unmatchedLyricLineCount: unmatchedLines,
            lyricLinesByCue: lyricLinesByCue
        )
    }

    /// The lyric text of units `start..<end`, widened to whole words, and how many
    /// units the widened text has.
    static func lyricFragment(lyrics: LyricsSequence, start: Int, end: Int) -> (text: String, units: Int, range: Range<Int>)? {
        guard start < end, start >= 0, end <= lyrics.count else { return nil }
        let firstLine = lyrics.unitLines[start]
        let lastLine = lyrics.unitLines[end - 1]
        let firstReading = lyrics.lineReadings[firstLine]
        let lastReading = lyrics.lineReadings[lastLine]
        let firstToken = firstReading.unitTokens[lyrics.unitOffsets[start]]
        let lastToken = lastReading.unitTokens[lyrics.unitOffsets[end - 1]]
        let widenedStart = lyrics.lineStarts[firstLine] + firstReading.tokens[firstToken].unitRange.lowerBound
        let widenedEnd = lyrics.lineStarts[lastLine] + lastReading.tokens[lastToken].unitRange.upperBound

        var pieces: [String] = []
        if firstLine == lastLine {
            pieces.append(firstReading.text(fromToken: firstToken, throughToken: lastToken)
                + firstReading.trailingMarks(afterToken: lastToken))
        } else {
            let firstLast = firstReading.tokens.count - 1
            pieces.append(firstReading.text(fromToken: firstToken, throughToken: firstLast)
                + firstReading.trailingMarks(afterToken: firstLast))
            if lastLine - firstLine > 1 {
                for line in (firstLine + 1)..<lastLine { pieces.append(lyrics.lines[line]) }
            }
            pieces.append(lastReading.text(fromToken: 0, throughToken: lastToken)
                + lastReading.trailingMarks(afterToken: lastToken))
        }
        var text = ""
        // Japanese and Chinese lines join directly; Latin words get one space.
        for piece in pieces.map({ $0.trimmingCharacters(in: .whitespaces) }) where !piece.isEmpty {
            if let last = text.unicodeScalars.last, let first = piece.unicodeScalars.first,
               isLatinLetterOrDigit(last) || isLatinPunctuation(last), isLatinLetterOrDigit(first) {
                text += " "
            }
            text += piece
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, widenedStart <= widenedEnd else { return nil }
        return (trimmed, widenedEnd - widenedStart, widenedStart..<widenedEnd)
    }

    /// True when a unit the correction would change or drop sits inside a run of
    /// `phraseUnits` recognized units that the lyrics contain exactly as heard.
    ///
    /// Recognition that hears a real phrase of the song is not mishearing: a cover or
    /// a TV version can sing that phrase where the record has other words, and the
    /// record would then overwrite what was sung. Misheard text (sounds off, or words
    /// the song does not have) is not protected.
    static func overwritesHeardLyricPhrase(
        cueUnits: [UInt32], fragmentUnits: [UInt32], lyricUnits: [UInt32], phraseUnits: Int
    ) -> Bool {
        guard phraseUnits > 0, cueUnits.count >= phraseUnits, lyricUnits.count >= phraseUnits else { return false }
        let changed = changedUnitPositions(from: cueUnits, to: fragmentUnits)
        guard !changed.isEmpty else { return false }
        var lyricRuns = Set<ArraySlice<UInt32>>()
        for start in 0...(lyricUnits.count - phraseUnits) {
            lyricRuns.insert(lyricUnits[start..<(start + phraseUnits)])
        }
        for start in 0...(cueUnits.count - phraseUnits) {
            let window = start..<(start + phraseUnits)
            guard changed.contains(where: { window.contains($0) }) else { continue }
            if lyricRuns.contains(cueUnits[window]) { return true }
        }
        return false
    }

    /// Positions in `source` that an edit to `target` substitutes or deletes
    /// (insertions change no recognized unit). Ties prefer keeping a unit.
    static func changedUnitPositions(from source: [UInt32], to target: [UInt32]) -> Set<Int> {
        let rows = source.count, columns = target.count
        guard rows > 0 else { return [] }
        guard columns > 0 else { return Set(0..<rows) }
        var cost = Array(repeating: Array(repeating: 0, count: columns + 1), count: rows + 1)
        for i in 0...rows { cost[i][0] = i }
        for j in 0...columns { cost[0][j] = j }
        for i in 1...rows {
            for j in 1...columns {
                let substitution = cost[i - 1][j - 1] + (source[i - 1] == target[j - 1] ? 0 : 1)
                cost[i][j] = min(substitution, cost[i - 1][j] + 1, cost[i][j - 1] + 1)
            }
        }
        var changed = Set<Int>()
        var i = rows, j = columns
        while i > 0 || j > 0 {
            if i > 0, j > 0, cost[i][j] == cost[i - 1][j - 1] + (source[i - 1] == target[j - 1] ? 0 : 1) {
                if source[i - 1] != target[j - 1] { changed.insert(i - 1) }
                i -= 1; j -= 1
            } else if j > 0, cost[i][j] == cost[i][j - 1] + 1 {
                j -= 1
            } else {
                changed.insert(i - 1)
                i -= 1
            }
        }
        return changed
    }

    private static func isLatinLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        (0x30...0x39).contains(scalar.value) || (0x41...0x5A).contains(scalar.value)
            || (0x61...0x7A).contains(scalar.value) || (0xC0...0x24F).contains(scalar.value)
    }

    private static func isLatinPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        ",.!?;:".unicodeScalars.contains(scalar)
    }

    /// Text compared as written, minus case, width, spaces and punctuation: equal
    /// keys mean the lyrics would change nothing visible.
    static func surfaceKey(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber, .nonspacingMark, .spacingMark:
                return true
            default:
                return false
            }
        }))
    }

    /// "1,2,3,5" and the like: a count-in, never a line to take from the lyrics.
    static func isDigitsAndPunctuation(_ text: String) -> Bool {
        var sawDigit = false
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .decimalNumber, .otherNumber, .letterNumber:
                sawDigit = true
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
                return false
            default:
                continue
            }
        }
        return sawDigit
    }
}
