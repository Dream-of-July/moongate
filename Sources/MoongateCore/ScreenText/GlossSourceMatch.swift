import Foundation

/// Whether a page the web search found speaks about a term: the test a found
/// page passes before it is stored as a gloss's source.
///
/// DeepSeek's search returns the pages it read for the whole batch, without
/// saying which answer each one backs, so a page is tied to a term by its own
/// title and snippet. Two ways to match, both on text folded for case and
/// width (NFKC, so "Ｍｕｓｅ" is "muse") with the middle dots of names unified:
///
/// 1. **Exact**: the term stands in the text as a word of its own — for Latin
///    terms whole words only ("Muse" is not in "Museum"), for Chinese,
///    Japanese and Korean terms any position (no spaces mark words there).
///    This is the same word test the gloss is later placed with
///    (`GlossInjector.occurrence`).
/// 2. **Close spelling** (terms of Latin letters only): the term's words
///    against every run of the same number of consecutive words of the text,
///    word by word. Each pair of words must match on its own: a word with a
///    digit in it exactly ("3" is not "2", "2.5" is one word), a word of
///    letters exactly or with normalised Levenshtein similarity
///    `1 − distance / max(length)` of at least `minimumSimilarity` (0.85).
///    That lets one source spelling of a name back another ("Alexandr" —
///    "Alexander": one edit in 9 letters, 0.89), while a word of up to six
///    letters still has to match exactly (one edit there is at most 0.83, so
///    "Chen" is not "Chan" and "Muse" never "Mused"), and a sibling version
///    never backs a product or model ("Gemini 3" is not "Gemini 2.5",
///    "iPhone 17" not "iPhone 16").
///    Characters of Chinese, Japanese and Korean end a word here.
///
/// An exact match is not taken either when the term ends in a digit and the
/// text goes on with a decimal part there ("Gemini 3" in "Gemini 3.5").
enum GlossSourceMatch {
    static let minimumSimilarity = 0.85
    /// Longer texts are only read this far: snippets are a few hundred characters.
    static let maximumTextLength = 4_000

    static func supports(term: String, text: String) -> Bool {
        let term = normalised(term.trimmingCharacters(in: .whitespacesAndNewlines))
        let text = normalised(String(text.prefix(maximumTextLength)))
        guard !term.isEmpty, !text.isEmpty else { return false }
        if namesExactly(term, in: text) { return true }
        guard term.unicodeScalars.contains(where: { ScreenTextFilter.script(of: $0) == .latin }),
              !term.unicodeScalars.contains(where: isCJK) else { return false }
        let wanted = words(of: term)
        let found = words(of: text)
        guard !wanted.isEmpty, found.count >= wanted.count else { return false }
        for start in 0...(found.count - wanted.count) {
            if zip(wanted, found[start..<(start + wanted.count)]).allSatisfy(closeEnough) { return true }
        }
        return false
    }

    /// The term as a word of its own, but not as the whole-number part of a
    /// longer version number.
    private static func namesExactly(_ term: String, in text: String) -> Bool {
        let endsInDigit = term.last?.isNumber ?? false
        var rest = text
        while let found = GlossInjector.occurrence(of: term, in: rest) {
            let tail = Array(rest[found.upperBound...].prefix(2))
            let continues = endsInDigit && tail.count == 2 && ".,".contains(tail[0]) && tail[1].isNumber
            if !continues { return true }
            rest = String(rest[found.upperBound...])
        }
        return false
    }

    /// One word of the term against one of the text.
    private static func closeEnough(_ wanted: String, _ found: String) -> Bool {
        if wanted == found { return true }
        if wanted.contains(where: \.isNumber) || found.contains(where: \.isNumber) { return false }
        let a = Array(wanted), b = Array(found)
        let longer = Double(max(a.count, b.count))
        // Lengths alone already rule most words out.
        guard Double(abs(a.count - b.count)) / longer <= 1 - minimumSimilarity else { return false }
        return 1 - Double(levenshtein(a, b)) / longer >= minimumSimilarity
    }

    /// Case and width folded, compatibility forms composed, and the several
    /// middle dots names are written with made one.
    static func normalised(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        return String(folded.map { "·・‧•∙".contains($0) ? "·" : $0 })
    }

    /// Runs of letters and digits; a point or comma between two digits stays
    /// in the word ("2.5"). Chinese, Japanese and Korean characters, spaces and
    /// other punctuation separate them.
    private static func words(of text: String) -> [String] {
        var words: [String] = []
        var current = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            let cjk = character.unicodeScalars.first.map(isCJK) ?? false
            if (character.isLetter || character.isNumber) && !cjk {
                current.append(character)
            } else if ".,".contains(character), current.last?.isNumber == true,
                      index + 1 < characters.count, characters[index + 1].isNumber {
                current.append(character)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch ScreenTextFilter.script(of: scalar) {
        case .han, .kana, .hangul: return true
        default: return false
        }
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                )
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
