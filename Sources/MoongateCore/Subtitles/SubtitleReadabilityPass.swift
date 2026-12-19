import Foundation

/// Output-stage readability pass for translated subtitles.
///
/// Runs once, after the translated lines are final and before the SRT and the
/// subtitle document are written. It gives a cue enough time to be read (by
/// extending into the silence after it, then by borrowing spare time from the
/// next cue), folds punctuation-only cues into a nearby neighbour, and merges a cue
/// that is still far too short into an adjacent one. It never drops text, never
/// moves a cue's start earlier and never creates an overlap.
///
/// Pure and deterministic: all arithmetic is in whole milliseconds, so the C#
/// mirror (`windows/MoongateCore/SubtitleReadabilityPass.cs`) produces the same
/// result. Both sides are checked against `Tests/fixtures/readability-pass.json`.
public enum SubtitleReadabilityPass {
    /// Every tunable of the pass. The reading-speed and minimum-duration values
    /// match `tools/subtitle_timing_eval/subtitle_timing_eval/readability.py`.
    public struct Constants: Sendable, Equatable {
        public var cjkCharactersPerSecond = 11.0
        public var cjkMinimumDurationSeconds = 0.9
        public var otherCharactersPerSecond = 21.0
        public var otherMinimumDurationSeconds = 0.8
        public var maximumRequiredSeconds = 6.0
        /// Silence kept between an extended cue and the next one.
        public var minimumGapSeconds = 0.08
        public var maximumExtensionSeconds = 1.5
        /// Borrowing only happens across a gap this small (the cues are back to back).
        public var borrowMaximumGapSeconds = 0.10
        public var maximumBorrowSeconds = 0.40
        /// A cue is merged only when it is shorter than this ...
        public var mergeBelowDurationSeconds = 0.7
        /// ... or shorter than this share of the time it needs.
        public var mergeBelowRequiredRatio = 0.6
        public var mergeMaximumGapSeconds = 0.35
        public var mergeMaximumCJKVisibleCount = 28
        public var mergeMaximumOtherVisibleCount = 84
        public var mergeMaximumSpanSeconds = 7.0

        public init() {}

        public static let standard = Constants()
    }

    public struct Cue: Sendable, Equatable {
        public var startMilliseconds: Int
        public var endMilliseconds: Int
        public var source: String
        /// The translated line; nil when the translation fell back to the source.
        public var translation: String?

        public init(startMilliseconds: Int, endMilliseconds: Int, source: String, translation: String?) {
            self.startMilliseconds = startMilliseconds
            self.endMilliseconds = endMilliseconds
            self.source = source
            self.translation = translation
        }
    }

    /// A result cue together with the input positions it was built from.
    struct TrackedCue {
        var cue: Cue
        var origins: [Int]
    }

    /// - Parameters:
    ///   - targetLanguage: language code of the translation (`zh-Hans`, `en`, ...).
    ///   - keepsLineStructure: true for song lyrics; cues are then never merged.
    public static func apply(
        _ cues: [Cue],
        targetLanguage: String?,
        keepsLineStructure: Bool = false,
        constants: Constants = .standard
    ) -> [Cue] {
        applyTracked(
            cues,
            targetLanguage: targetLanguage,
            keepsLineStructure: keepsLineStructure,
            constants: constants
        ).map(\.cue)
    }

    // MARK: - Text measures

    /// Characters a viewer has to read: everything except whitespace,
    /// punctuation and combining marks. Counted per Unicode scalar so that both
    /// platforms agree.
    public static func visibleCount(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars where isVisible(scalar) {
            count += 1
        }
        return count
    }

    /// The line the viewer reads first: the translation, or the source when the
    /// translation is missing.
    public static func readingText(of cue: Cue) -> String {
        if let translation = cue.translation, !isBlank(translation) {
            return translation
        }
        return cue.source
    }

    /// True when the cue has text but neither line carries a letter or a digit.
    public static func isPunctuationOnly(_ cue: Cue) -> Bool {
        let translation = cue.translation ?? ""
        if hasLetterOrDigit(cue.source) || hasLetterOrDigit(translation) { return false }
        return !isBlank(cue.source) || !isBlank(translation)
    }

    public static func usesCJKReadingSpeed(_ cue: Cue, targetLanguage: String?) -> Bool {
        if let translation = cue.translation, !isBlank(translation) {
            let code = (targetLanguage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !code.isEmpty {
                return cjkLanguagePrefixes.contains { code.hasPrefix($0) }
            }
            return looksCJK(translation)
        }
        return looksCJK(cue.source)
    }

    /// Time the cue needs on screen, in milliseconds.
    public static func requiredMilliseconds(
        for cue: Cue,
        targetLanguage: String?,
        constants: Constants = .standard
    ) -> Int {
        let cjk = usesCJKReadingSpeed(cue, targetLanguage: targetLanguage)
        let rate = cjk ? constants.cjkCharactersPerSecond : constants.otherCharactersPerSecond
        let floor = cjk ? constants.cjkMinimumDurationSeconds : constants.otherMinimumDurationSeconds
        let reading = Double(visibleCount(readingText(of: cue))) / rate
        return milliseconds(min(max(floor, reading), constants.maximumRequiredSeconds))
    }

    // MARK: - Pass

    private struct Item {
        var cue: Cue
        var origins: [Int]
        var fixedSourceWindow = false
        /// How far the end has already moved by extension / by borrowing, so the
        /// caps hold for the whole run and not per round.
        var extended = 0
        var borrowed = 0

        var duration: Int { cue.endMilliseconds - cue.startMilliseconds }
    }

    static func applyTracked(
        _ cues: [Cue],
        targetLanguage: String?,
        keepsLineStructure: Bool,
        constants: Constants,
        fixedOriginalPositions: Set<Int> = []
    ) -> [TrackedCue] {
        var items = cues.enumerated().map {
            Item(cue: $1, origins: [$0], fixedSourceWindow: fixedOriginalPositions.contains($0))
        }
        let minimumGap = milliseconds(constants.minimumGapSeconds)
        let maximumExtension = milliseconds(constants.maximumExtensionSeconds)
        let borrowMaximumGap = milliseconds(constants.borrowMaximumGapSeconds)
        let maximumBorrow = milliseconds(constants.maximumBorrowSeconds)
        let mergeBelowDuration = milliseconds(constants.mergeBelowDurationSeconds)
        let mergeMaximumGap = milliseconds(constants.mergeMaximumGapSeconds)
        let mergeMaximumSpan = milliseconds(constants.mergeMaximumSpanSeconds)

        func required(_ item: Item) -> Int {
            requiredMilliseconds(for: item.cue, targetLanguage: targetLanguage, constants: constants)
        }

        // Step 1: a punctuation-only cue joins the spoken cue right before it,
        // or else the one right after it. "Right" means within the merge gap: a
        // pause or reaction cue ("...", "?!") far from any line stays its own
        // cue, so no line is stretched across a silence to reach it.
        func foldPunctuationOnlyCues() -> Bool {
            var changed = false
            var index = 0
            while index < items.count {
                let item = items[index]
                guard !item.fixedSourceWindow, isPunctuationOnly(item.cue) else {
                    index += 1
                    continue
                }
                if index > 0, !items[index - 1].fixedSourceWindow, !isPunctuationOnly(items[index - 1].cue) {
                    let previous = items[index - 1]
                    // Cover the folded cue's time, without running into the cue after it.
                    var end = max(previous.cue.endMilliseconds, item.cue.endMilliseconds)
                    if index + 1 < items.count, end > items[index + 1].cue.startMilliseconds {
                        end = max(previous.cue.endMilliseconds, items[index + 1].cue.startMilliseconds)
                    }
                    let spanLimit = previous.cue.startMilliseconds + mergeMaximumSpan
                    // Past the span limit only a stray fragment (a split-off quote)
                    // is still folded, and the line is not stretched beyond the limit;
                    // a long pause cue keeps its own time.
                    if item.cue.startMilliseconds - previous.cue.endMilliseconds <= mergeMaximumGap,
                       end <= spanLimit || item.duration < mergeBelowDuration {
                        items[index - 1].cue.endMilliseconds = max(previous.cue.endMilliseconds, min(end, spanLimit))
                        items[index - 1].cue.source += item.cue.source
                        if let translation = previous.cue.translation {
                            items[index - 1].cue.translation = translation + (item.cue.translation ?? item.cue.source)
                        }
                        items[index - 1].origins += item.origins
                        items.remove(at: index)
                        changed = true
                        continue
                    }
                }
                if index + 1 < items.count, !items[index + 1].fixedSourceWindow,
                   !isPunctuationOnly(items[index + 1].cue),
                   items[index + 1].cue.startMilliseconds - item.cue.endMilliseconds <= mergeMaximumGap {
                    // The next cue keeps its start; only the text moves.
                    items[index + 1].cue.source = item.cue.source + items[index + 1].cue.source
                    if let translation = items[index + 1].cue.translation {
                        items[index + 1].cue.translation = (item.cue.translation ?? item.cue.source) + translation
                    }
                    items[index + 1].origins = item.origins + items[index + 1].origins
                    items.remove(at: index)
                    changed = true
                    continue
                }
                index += 1
            }
            return changed
        }

        // Step 2: extend a short cue into the silence after it.
        func extendIntoGaps() -> Bool {
            var changed = false
            for index in items.indices {
                let item = items[index]
                guard !item.fixedSourceWindow else { continue }
                let need = required(item)
                guard item.duration < need else { continue }
                var limit = min(
                    item.cue.startMilliseconds + need,
                    item.cue.endMilliseconds + (maximumExtension - item.extended)
                )
                if index + 1 < items.count {
                    limit = min(limit, items[index + 1].cue.startMilliseconds - minimumGap)
                }
                guard limit > item.cue.endMilliseconds else { continue }
                items[index].extended += limit - item.cue.endMilliseconds
                items[index].cue.endMilliseconds = limit
                changed = true
            }
            return changed
        }

        // Step 3: move the boundary with a back-to-back next cue that has time to spare.
        func borrowFromNext() -> Bool {
            var changed = false
            guard items.count >= 2 else { return false }
            for index in 0..<(items.count - 1) {
                let item = items[index]
                let next = items[index + 1]
                guard !item.fixedSourceWindow, !next.fixedSourceWindow else { continue }
                let deficit = required(item) - item.duration
                guard deficit > 0 else { continue }
                let gap = next.cue.startMilliseconds - item.cue.endMilliseconds
                guard gap >= 0, gap <= borrowMaximumGap else { continue }
                let slack = next.duration - required(next)
                let shift = min(deficit, slack, maximumBorrow - item.borrowed)
                guard shift > 0 else { continue }
                items[index].cue.endMilliseconds += shift
                items[index].borrowed += shift
                items[index + 1].cue.startMilliseconds += shift
                changed = true
            }
            return changed
        }

        func isBadlyUnreadable(_ item: Item) -> Bool {
            item.duration < mergeBelowDuration
                || Double(item.duration) < constants.mergeBelowRequiredRatio * Double(required(item))
        }

        func merged(_ left: Item, _ right: Item) -> Item? {
            guard !left.fixedSourceWindow, !right.fixedSourceWindow else { return nil }
            // A cue that fell back to its source is not mixed with a translated
            // one: the merged translation line would repeat the source text.
            guard (left.cue.translation == nil) == (right.cue.translation == nil) else { return nil }
            // Punctuation-only cues are step 1's business (joined without a space, or left alone).
            guard !isPunctuationOnly(left.cue), !isPunctuationOnly(right.cue) else { return nil }
            guard right.cue.startMilliseconds - left.cue.endMilliseconds <= mergeMaximumGap else { return nil }
            guard right.cue.endMilliseconds - left.cue.startMilliseconds <= mergeMaximumSpan else { return nil }
            var translation: String?
            if let leftTranslation = left.cue.translation, let rightTranslation = right.cue.translation {
                translation = joinedLine(leftTranslation, rightTranslation)
            }
            let cue = Cue(
                startMilliseconds: left.cue.startMilliseconds,
                endMilliseconds: max(left.cue.endMilliseconds, right.cue.endMilliseconds),
                source: joinedLine(left.cue.source, right.cue.source),
                translation: translation
            )
            let limit = usesCJKReadingSpeed(cue, targetLanguage: targetLanguage)
                ? constants.mergeMaximumCJKVisibleCount
                : constants.mergeMaximumOtherVisibleCount
            guard visibleCount(readingText(of: cue)) <= limit else { return nil }
            var item = Item(cue: cue, origins: left.origins + right.origins)
            // The merged cue ends where the right one ends, so it inherits its caps.
            item.extended = right.extended
            item.borrowed = right.borrowed
            return item
        }

        // Step 4: merge a cue that is still badly unreadable into a neighbour.
        func mergeUnreadableCues() -> Bool {
            var changed = false
            var index = 0
            while index < items.count {
                guard isBadlyUnreadable(items[index]) else {
                    index += 1
                    continue
                }
                let withPrevious = index > 0 ? merged(items[index - 1], items[index]) : nil
                let withNext = index + 1 < items.count ? merged(items[index], items[index + 1]) : nil
                var usePrevious = withPrevious != nil
                if let previous = withPrevious, let next = withNext {
                    // Lower characters per second wins; a tie goes to the previous cue.
                    let previousCount = visibleCount(readingText(of: previous.cue))
                    let nextCount = visibleCount(readingText(of: next.cue))
                    usePrevious = previousCount * max(next.duration, 1) <= nextCount * max(previous.duration, 1)
                }
                if usePrevious, let previous = withPrevious {
                    items[index - 1] = previous
                    items.remove(at: index)
                    index -= 1
                    changed = true
                } else if let next = withNext {
                    items[index] = next
                    items.remove(at: index + 1)
                    changed = true
                } else {
                    index += 1
                }
            }
            return changed
        }

        // The first round is steps 1, 2, 3, 4 in order. Later rounds only pick up
        // what an earlier step made possible (step 5: a merged cue is extended
        // again; a punctuation-only cue an extended line now reaches is folded),
        // until nothing moves. Ends and starts only move later and the cue count
        // only falls, so this settles quickly; the bound is a safety net.
        var round = 0
        while round < 32 {
            round += 1
            var changed = foldPunctuationOnlyCues()
            if extendIntoGaps() { changed = true }
            if borrowFromNext() { changed = true }
            if !keepsLineStructure, mergeUnreadableCues() { changed = true }
            if !changed { break }
        }
        return items.map { TrackedCue(cue: $0.cue, origins: $0.origins) }
    }

    // MARK: - Helpers

    private static let cjkLanguagePrefixes = ["zh", "ja", "ko", "yue", "cmn"]

    static func milliseconds(_ seconds: Double) -> Int {
        Int((seconds * 1000).rounded(.toNearestOrAwayFromZero))
    }

    private static func isBlank(_ text: String) -> Bool {
        !text.unicodeScalars.contains { !isSeparator($0) }
    }

    private static func isSeparator(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator, .control, .format:
            return true
        default:
            return false
        }
    }

    private static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator, .control, .format,
             .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .nonspacingMark, .enclosingMark:
            return false
        default:
            return true
        }
    }

    private static func hasLetterOrDigit(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }
    }

    /// Same ranges as `CJK_RE` in the timing-eval tool: Han, kana, Hangul syllables.
    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3040...0x30FF, 0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    /// At least 30% of the non-space characters are CJK (the eval tool's rule).
    private static func looksCJK(_ text: String) -> Bool {
        var total = 0
        var cjk = 0
        for scalar in text.unicodeScalars where !isSeparator(scalar) {
            total += 1
            if isCJK(scalar) { cjk += 1 }
        }
        return total > 0 && cjk * 10 >= total * 3
    }

    /// Joins two lines with one space; line breaks inside either side become a
    /// space, so a merged cue never has more than one line per language.
    private static func joinedLine(_ left: String, _ right: String) -> String {
        let parts = [singleLine(left), singleLine(right)].filter { !$0.isEmpty }
        return parts.joined(separator: " ")
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

// MARK: - Translator adapter

extension SubtitleReadabilityPass {
    /// Runs the pass on the translator's aligned arrays and returns them in the
    /// same shape (still one translated line per cue). Cues the pass did not
    /// touch keep their original timestamps byte for byte. Input the pass cannot
    /// read (mismatched counts, an unparsable timestamp) is returned unchanged.
    static func apply(
        cues: [SubtitleCue],
        translatedLines: [(text: String, usedSourceFallback: Bool)],
        targetLanguage: String?,
        keepsLineStructure: Bool,
        constants: Constants = .standard
    ) -> (cues: [SubtitleCue], translatedLines: [(text: String, usedSourceFallback: Bool)]) {
        let result = applyTrackingOrigins(
            cues: cues,
            translatedLines: translatedLines,
            targetLanguage: targetLanguage,
            keepsLineStructure: keepsLineStructure,
            constants: constants
        )
        return (result.cues, result.translatedLines)
    }

    private struct ShortReplyWindow: Hashable {
        let start: String
        let end: String
        let text: String
    }

    /// A narrow display guard, not speech timing or a speaker assignment.
    /// Only reuse an unchanged question-shaped acknowledgement from the source.
    private static func shortReplyWindows(in cues: [SubtitleCue]) -> [Int: ShortReplyWindow] {
        let replies: Set<String> = ["네", "예", "응", "아니요", "嗯", "はい", "yes", "yeah", "no", "huh", "hm", "hmm"]
        var times: [(start: Double, end: Double)] = []
        times.reserveCapacity(cues.count)
        for cue in cues {
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end),
                  start.isFinite, end.isFinite, start >= 0, start < end,
                  start >= (times.last?.start ?? 0) else { return [:] }
            times.append((start, end))
        }

        var windows: [Int: ShortReplyWindow] = [:]
        var previousEnd = 0.0
        for i in cues.indices {
            let cue = cues[i]
            let time = times[i]
            defer { previousEnd = max(previousEnd, time.end) }
            let line = cue.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard time.start >= previousEnd, time.end - time.start <= 0.75,
                  i + 1 == times.count || time.end <= times[i + 1].start,
                  let mark = line.last, "?？".contains(mark),
                  replies.contains(String(line.dropLast())) else { continue }
            windows[i] = ShortReplyWindow(start: cue.start, end: cue.end, text: cue.text)
        }
        return windows
    }

    /// A reply is eligible only if it retained the exact source words and
    /// nonoverlapping timing through the earlier steps. This is not a voice ID.
    static func unchangedShortReplyPositions(in cues: [SubtitleCue], source: [SubtitleCue]) -> Set<Int> {
        let original = Set(shortReplyWindows(in: source).values)
        guard !original.isEmpty else { return [] }
        return Set(shortReplyWindows(in: cues).compactMap { original.contains($0.value) ? $0.key : nil })
    }

    /// `apply`, plus for every output cue the input cues it came from, in order.
    static func applyTrackingOrigins(
        cues: [SubtitleCue],
        translatedLines: [(text: String, usedSourceFallback: Bool)],
        targetLanguage: String?,
        keepsLineStructure: Bool,
        sourceForShortReplies: [SubtitleCue] = [],
        fixedSemanticFallbacks: Set<Int> = [],
        fixedRecordedWindows: Set<Int> = [],
        constants: Constants = .standard
    ) -> (cues: [SubtitleCue], translatedLines: [(text: String, usedSourceFallback: Bool)], origins: [[Int]]) {
        let unchanged = (cues, translatedLines, cues.indices.map { [$0] })
        guard !cues.isEmpty, cues.count == translatedLines.count else { return unchanged }
        var input: [Cue] = []
        input.reserveCapacity(cues.count)
        for (cue, line) in zip(cues, translatedLines) {
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else {
                return unchanged
            }
            input.append(Cue(
                startMilliseconds: milliseconds(start),
                endMilliseconds: milliseconds(end),
                source: cue.text,
                translation: line.usedSourceFallback ? nil : line.text
            ))
        }
        // Meaning-contradicting translations already fell back to the exact
        // source. Do not borrow their time or merge their original words into a neighbor.
        var fixed = fixedSemanticFallbacks.union(fixedRecordedWindows)
        if !keepsLineStructure, !sourceForShortReplies.isEmpty {
            fixed.formUnion(unchangedShortReplyPositions(in: cues, source: sourceForShortReplies))
        }
        let result = applyTracked(
            input,
            targetLanguage: targetLanguage,
            keepsLineStructure: keepsLineStructure,
            constants: constants,
            fixedOriginalPositions: fixed
        )
        let renumber = result.count != cues.count
        var outputCues: [SubtitleCue] = []
        var outputLines: [(text: String, usedSourceFallback: Bool)] = []
        var outputOrigins: [[Int]] = []
        outputCues.reserveCapacity(result.count)
        outputLines.reserveCapacity(result.count)
        for (position, tracked) in result.enumerated() {
            guard let first = tracked.origins.first, let last = tracked.origins.last else { continue }
            outputOrigins.append(tracked.origins)
            let startUnchanged = tracked.cue.startMilliseconds == input[first].startMilliseconds
            let endUnchanged = tracked.cue.endMilliseconds == input[last].endMilliseconds
            outputCues.append(SubtitleCue(
                index: renumber ? position + 1 : cues[first].index,
                start: startUnchanged ? cues[first].start : secondsToSRTTime(Double(tracked.cue.startMilliseconds) / 1000),
                end: endUnchanged ? cues[last].end : secondsToSRTTime(Double(tracked.cue.endMilliseconds) / 1000),
                text: tracked.cue.source,
                sourceFragments: tracked.origins.flatMap { cues[$0].sourceFragments }
            ))
            if let translation = tracked.cue.translation {
                outputLines.append((text: translation, usedSourceFallback: false))
            } else {
                outputLines.append((text: tracked.cue.source, usedSourceFallback: true))
            }
        }
        return (outputCues, outputLines, outputOrigins)
    }
}
