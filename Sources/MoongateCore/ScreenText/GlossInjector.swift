import Foundation

/// Puts a short explanation in brackets after a term, in the text that is
/// shown: "山姆·奥特曼（OpenAI CEO）", or "Sam Altman (OpenAI CEO)" in a
/// translation without CJK characters. The translation and the subtitle files
/// are never changed; the result exists only where it is drawn or burned.
public enum GlossInjector {
    public enum Deferral: String, Sendable, Equatable {
        /// Unverified, removed by the person, or empty.
        case notInjectable
        case termNotFound
        /// The translation already explains the term in brackets.
        case alreadyAnnotated
        /// The cue is on screen for too short a time to read more.
        case tooBrief
        /// With the gloss the cue no longer fits in two lines.
        case doesNotFit
        /// Too close to another gloss, or the cue already carries one.
        case tooClose
        /// The video already has as many glosses as it may.
        case limitReached
        /// The cue the gloss names is not in the subtitles any more.
        case cueNotFound
        /// Another gloss already explains the same term.
        case duplicateTerm
        /// With the gloss a Chinese line would hold kana or hangul, and be
        /// taken for a line of the original where lines are told apart by script.
        case changesScript
    }

    public enum Outcome: Sendable, Equatable {
        /// The cue's translation with the gloss in it.
        case injected(String)
        /// Not in this cue; the caller may try the term's next occurrence.
        case deferred(Deferral)
    }

    /// The translation of one cue with `gloss` right after the first
    /// occurrence of its term.
    ///
    /// The result has to fit in two lines by the rules subtitles are wrapped
    /// with (`SubtitleLayout.lines`), and the brackets must stay on one line.
    /// When the automatic wrap would break inside them, the line is broken
    /// just outside instead, if both halves then fit.
    public static func inject(
        _ gloss: ScreenTextDocument.Gloss,
        into translation: String,
        cueDuration: Double,
        layout: SubtitleLayout,
        constants: ScreenTextConstants = .standard
    ) -> Outcome {
        let term = gloss.term.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = gloss.gloss.trimmingCharacters(in: .whitespacesAndNewlines)
        guard gloss.isInjectable, !term.isEmpty, !explanation.isEmpty,
              isSingleLine(term), isSingleLine(explanation) else { return .deferred(.notInjectable) }
        guard let found = occurrence(of: term, in: translation) else { return .deferred(.termNotFound) }
        if let next = translation[found.upperBound...].first(where: { !$0.isWhitespace }), next == "（" || next == "(" {
            return .deferred(.alreadyAnnotated)
        }
        guard cueDuration.isFinite, cueDuration >= constants.glossMinimumCueDuration else {
            return .deferred(.tooBrief)
        }

        // Full-width brackets in CJK text, ordinary ones after a space elsewhere.
        let bracketed = SubtitleLayout.containsCJK(translation) ? "（\(explanation)）" : " (\(explanation))"
        let visible = bracketed.trimmingCharacters(in: .whitespaces)
        let before = String(translation[..<found.upperBound])
        let after = String(translation[found.upperBound...])
        let termStart = String(translation[..<found.lowerBound])
        let fits = { (text: String) -> Bool in
            let lines = layout.lines(translation: text, original: nil)
            return lines.count <= constants.glossMaximumLines && lines.contains { $0.text.contains(visible) }
        }

        // Where lines are told apart by their script (a burned bilingual cue),
        // every line must still read as the translation: a reading in kana or
        // hangul inside a Chinese line would make it count as the original.
        let roleBound = SubtitleLayout.splitLines(translation).allSatisfy(SubtitleLayout.isSimplifiedChineseLine)
        let keepsRole = { (text: String) -> Bool in
            !roleBound || SubtitleLayout.splitLines(text).allSatisfy(SubtitleLayout.isSimplifiedChineseLine)
        }

        let plain = before + bracketed + after
        guard keepsRole(plain) else { return .deferred(.changesScript) }
        if fits(plain) { return .injected(plain) }

        // A single line that wraps inside the brackets: break it ourselves,
        // after the brackets or before the term.
        guard !translation.contains("\n") else { return .deferred(.doesNotFit) }
        let broken = [
            before + bracketed + "\n" + after,
            termStart + "\n" + String(translation[found.lowerBound..<found.upperBound]) + bracketed + after,
        ]
        for candidate in broken
        where SubtitleLayout.splitLines(candidate).count == 2 && keepsRole(candidate) && fits(candidate) {
            return .injected(SubtitleLayout.splitLines(candidate).joined(separator: "\n"))
        }
        return .deferred(.doesNotFit)
    }

    /// Where `text` says `term` as a word of its own: the first occurrence
    /// written the same way, else the first in another case.
    ///
    /// A term that starts or ends with a letter or digit of a script written
    /// with spaces is not found inside a longer word: "AI" is neither in "said"
    /// nor in "OpenAI", while "AI模型" and "AI's" do say it.
    static func occurrence(of term: String, in text: String) -> Range<String.Index>? {
        guard let first = term.first, let last = term.last else { return nil }
        let guardsStart = isWordCharacter(first)
        let guardsEnd = isWordCharacter(last)
        for options: String.CompareOptions in [[], .caseInsensitive] {
            var from = text.startIndex
            while from < text.endIndex, let found = text.range(of: term, options: options, range: from..<text.endIndex) {
                let insideBefore = guardsStart && found.lowerBound > text.startIndex
                    && isWordCharacter(text[text.index(before: found.lowerBound)])
                let insideAfter = guardsEnd && found.upperBound < text.endIndex && isWordCharacter(text[found.upperBound])
                if !insideBefore, !insideAfter, !found.isEmpty { return found }
                from = text.index(after: found.lowerBound)
            }
        }
        return nil
    }

    /// No line break or control character: what goes in brackets comes from a
    /// model and must stay inside the line it is put in, on screen, in the
    /// burned ASS and in an exported subtitle file.
    static func isSingleLine(_ text: String) -> Bool {
        !text.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        }
    }

    /// A letter or digit of a script whose words are set apart by spaces.
    private static func isWordCharacter(_ character: Character) -> Bool {
        guard character.isLetter || character.isNumber, let scalar = character.unicodeScalars.first else { return false }
        switch ScreenTextFilter.script(of: scalar) {
        case .han, .kana, .hangul, .thai: return false
        default: return true
        }
    }

    /// Every gloss of one cue that fits, each added to what the ones before it
    /// left. `deferred` lists the others with the reason.
    public static func inject(
        _ glosses: [ScreenTextDocument.Gloss],
        into translation: String,
        cueDuration: Double,
        layout: SubtitleLayout,
        constants: ScreenTextConstants = .standard
    ) -> (text: String, injected: [String], deferred: [String: Deferral]) {
        var text = translation
        var injected: [String] = []
        var deferred: [String: Deferral] = [:]
        for gloss in glosses {
            switch inject(gloss, into: text, cueDuration: cueDuration, layout: layout, constants: constants) {
            case .injected(let result):
                text = result
                injected.append(gloss.id)
            case .deferred(let reason):
                deferred[gloss.id] = reason
            }
        }
        return (text, injected, deferred)
    }

    // MARK: Planning

    /// A cue as it is shown: where it is, when, and its translation.
    public struct Cue: Sendable, Equatable {
        public var key: SubtitleDocument.CueKey
        public var start: Double
        public var end: Double
        public var translation: String

        public init(key: SubtitleDocument.CueKey, start: Double, end: Double, translation: String) {
            self.key = key
            self.start = start
            self.end = end
            self.translation = translation
        }
    }

    public struct Assignment: Sendable, Equatable {
        public var glossID: String
        /// The cue's translation with the gloss in it.
        public var text: String

        public init(glossID: String, text: String) {
            self.glossID = glossID
            self.text = text
        }
    }

    public struct Plan: Sendable, Equatable {
        /// The cues that show a gloss.
        public var assignments: [SubtitleDocument.CueKey: Assignment]
        /// The glosses that are shown nowhere, with the last reason.
        public var unplaced: [String: Deferral]

        public func text(for key: SubtitleDocument.CueKey) -> String? {
            assignments[key]?.text
        }
    }

    /// Which cue shows which gloss, for the whole video.
    ///
    /// Each term is explained once, in the cue its gloss names or, when it
    /// does not fit there, in the next cue within `glossDeferralWindow` seconds
    /// that says the term. A gloss of a term that is shown nowhere does not
    /// keep a later gloss of the same term out. Glosses are at least
    /// `minimumGlossSpacing` seconds apart and there are at most
    /// `maximumGlossesPerVideo`; earlier ones win.
    public static func plan(
        cues: [Cue],
        glosses: [ScreenTextDocument.Gloss],
        layout: SubtitleLayout,
        constants: ScreenTextConstants = .standard
    ) -> Plan {
        var position: [SubtitleDocument.CueKey: Int] = [:]
        for (index, cue) in cues.enumerated() where position[cue.key] == nil { position[cue.key] = index }

        var plan = Plan(assignments: [:], unplaced: [:])
        var anchored: [(gloss: ScreenTextDocument.Gloss, cue: Int)] = []
        for gloss in glosses {
            guard gloss.isInjectable, !gloss.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  isSingleLine(gloss.term.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                plan.unplaced[gloss.id] = .notInjectable
                continue
            }
            guard let cue = position[gloss.cueKey] else {
                plan.unplaced[gloss.id] = .cueNotFound
                continue
            }
            anchored.append((gloss, cue))
        }
        anchored.sort { cues[$0.cue].start != cues[$1.cue].start ? cues[$0.cue].start < cues[$1.cue].start : $0.cue < $1.cue }

        var usedStarts: [Double] = []
        // The terms already explained somewhere.
        var terms = Set<String>()
        for (gloss, anchor) in anchored {
            // A term explained twice keeps the gloss of its earlier cue; one
            // that found no place there leaves the term to the next gloss.
            let term = gloss.term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !terms.contains(term) else {
                plan.unplaced[gloss.id] = .duplicateTerm
                continue
            }
            guard plan.assignments.count < constants.maximumGlossesPerVideo else {
                plan.unplaced[gloss.id] = .limitReached
                continue
            }
            let anchorStart = cues[anchor].start
            var reason = Deferral.termNotFound
            for index in anchor..<cues.count {
                let cue = cues[index]
                guard cue.start <= anchorStart + constants.glossDeferralWindow else { break }
                guard occurrence(of: gloss.term.trimmingCharacters(in: .whitespacesAndNewlines), in: cue.translation) != nil
                else { continue }
                guard plan.assignments[cue.key] == nil,
                      usedStarts.allSatisfy({ abs($0 - cue.start) >= constants.minimumGlossSpacing }) else {
                    reason = .tooClose
                    continue
                }
                switch inject(gloss, into: cue.translation, cueDuration: cue.end - cue.start, layout: layout, constants: constants) {
                case .injected(let text):
                    plan.assignments[cue.key] = Assignment(glossID: gloss.id, text: text)
                    usedStarts.append(cue.start)
                    terms.insert(term)
                case .deferred(let deferral):
                    reason = deferral
                    continue
                }
                break
            }
            if !plan.assignments.values.contains(where: { $0.glossID == gloss.id }) {
                plan.unplaced[gloss.id] = reason
            }
        }
        return plan
    }
}
