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
///    against every run of the same number of consecutive words of the text;
///    a run counts when its normalised Levenshtein similarity
///    `1 − distance / max(length)` is at least `minimumSimilarity` (0.85).
///    That lets one source spelling of a name back another
///    ("Alexandr Wang" — "Alexander Wang (알렉산더 왕)": one edit in 14
///    characters, 0.93), while a word of four letters still has to match
///    exactly (one edit there is 0.75), and "Muse" never matches "Mused".
///    Characters of Chinese, Japanese and Korean end a word here.
enum GlossSourceMatch {
    static let minimumSimilarity = 0.85
    /// Longer texts are only read this far: snippets are a few hundred characters.
    static let maximumTextLength = 4_000

    static func supports(term: String, text: String) -> Bool {
        let term = normalised(term.trimmingCharacters(in: .whitespacesAndNewlines))
        let text = normalised(String(text.prefix(maximumTextLength)))
        guard !term.isEmpty, !text.isEmpty else { return false }
        if GlossInjector.occurrence(of: term, in: text) != nil { return true }
        guard term.unicodeScalars.contains(where: { ScreenTextFilter.script(of: $0) == .latin }),
              !term.unicodeScalars.contains(where: isCJK) else { return false }
        let wanted = words(of: term)
        guard !wanted.isEmpty else { return false }
        let target = Array(wanted.joined(separator: " "))
        let found = words(of: text)
        guard found.count >= wanted.count else { return false }
        for start in 0...(found.count - wanted.count) {
            let window = Array(found[start..<(start + wanted.count)].joined(separator: " "))
            // Lengths alone already rule most windows out.
            let longer = Double(max(window.count, target.count))
            guard Double(abs(window.count - target.count)) / longer <= 1 - minimumSimilarity else { continue }
            if 1 - Double(levenshtein(window, target)) / longer >= minimumSimilarity { return true }
        }
        return false
    }

    /// Case and width folded, compatibility forms composed, and the several
    /// middle dots names are written with made one.
    static func normalised(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        return String(folded.map { "·・‧•∙".contains($0) ? "·" : $0 })
    }

    /// Runs of letters and digits; Chinese, Japanese and Korean characters,
    /// spaces and punctuation separate them.
    private static func words(of text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for character in text {
            let cjk = character.unicodeScalars.first.map(isCJK) ?? false
            if (character.isLetter || character.isNumber) && !cjk {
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
