import Foundation

/// A text turned into its reading: a sequence of comparison units (romaji letters
/// and digits for Japanese, pinyin letters for Chinese, the letters themselves for
/// Latin script) that points back at the words of the original text.
///
/// Lyrics and recognized subtitles are compared in this space, never as written:
/// 星空 and ほしぞら read the same, and a misheard word that sounds like the sung
/// one stays close. Only whole words are ever taken from the original text.
public struct LyricsReading: Sendable, Equatable {
    public struct Token: Sendable, Equatable {
        /// The word in `text`, as UTF-16 offsets.
        public let utf16Range: Range<Int>
        /// Its comparison units in `units`; empty when the word reads as nothing
        /// (a lone prolonged-sound mark, say).
        public var unitRange: Range<Int>
        /// The word is written in Latin letters or digits only.
        public let isLatin: Bool
    }

    /// The text as given.
    public let text: String
    /// Unicode scalar values of the comparison units.
    public let units: [UInt32]
    /// For every unit, the index of its word in `tokens`.
    public let unitTokens: [Int]
    public let tokens: [Token]

    public init(text: String, units: [UInt32], unitTokens: [Int], tokens: [Token]) {
        self.text = text
        self.units = units
        self.unitTokens = unitTokens
        self.tokens = tokens
    }

    public var count: Int { units.count }
    public var isEmpty: Bool { units.isEmpty }

    /// The units as a string, for debugging and for the `lyrics-check` output.
    public var unitString: String {
        String(String.UnicodeScalarView(units.compactMap(Unicode.Scalar.init)))
    }

    /// Every unit is a digit: a counted-in "1, 2, 3", never a sung line to correct.
    public var isDigitsOnly: Bool {
        !units.isEmpty && units.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// The text of `tokens[first...last]` as written, with what lies between them.
    public func text(fromToken first: Int, throughToken last: Int) -> String {
        guard tokens.indices.contains(first), tokens.indices.contains(last), first <= last else { return "" }
        let utf16 = Array(text.utf16)
        let lower = tokens[first].utf16Range.lowerBound
        let upper = tokens[last].utf16Range.upperBound
        guard lower <= upper, upper <= utf16.count else { return "" }
        return String(decoding: utf16[lower..<upper], as: UTF16.self)
    }

    /// Exclamation and question marks (and a Japanese full stop) right after a word,
    /// so a corrected line keeps the "！" the lyrics put there.
    public func trailingMarks(afterToken index: Int) -> String {
        guard tokens.indices.contains(index) else { return "" }
        let utf16 = Array(text.utf16)
        let start = tokens[index].utf16Range.upperBound
        guard start < utf16.count else { return "" }
        let rest = String(decoding: utf16[start...], as: UTF16.self)
        let kept: Set<Character> = ["!", "?", "！", "？", "。", "…"]
        return String(rest.prefix { kept.contains($0) })
    }
}

/// Turns text into a `LyricsReading`. Injectable so the scoring and the cue
/// alignment can be tested with a predictable reading.
public protocol LyricsReadingNormalizing: Sendable {
    /// Part of the scoring's `algorithmVersion`: a change of rules changes it.
    var algorithmVersion: Int { get }
    func reading(of text: String, languageCode: String?) -> LyricsReading
}

/// The romaji folding rules, the same on both sides of every comparison:
/// long vowels and doubled consonants collapse, を/ぢ/づ read as お/じ/ず.
enum LyricsRomajiFolding {
    static func isVowel(_ scalar: UInt32) -> Bool {
        scalar == 0x61 || scalar == 0x65 || scalar == 0x69 || scalar == 0x6F || scalar == 0x75
    }

    static func isASCIILetter(_ scalar: UInt32) -> Bool {
        (0x61...0x7A).contains(scalar)
    }

    /// Folds `units` (lowercase, diacritics already stripped) and keeps the token
    /// of every unit that survives.
    static func fold(units: [UInt32], tokens: [Int]) -> (units: [UInt32], tokens: [Int]) {
        // Pass 1: dji/di → ji, dzu/du → zu, wo → o.
        var substituted: [UInt32] = []
        var substitutedTokens: [Int] = []
        substituted.reserveCapacity(units.count)
        substitutedTokens.reserveCapacity(units.count)
        let d: UInt32 = 0x64, j: UInt32 = 0x6A, z: UInt32 = 0x7A, i: UInt32 = 0x69, u: UInt32 = 0x75
        let w: UInt32 = 0x77, o: UInt32 = 0x6F
        var index = 0
        while index < units.count {
            let unit = units[index]
            let next = index + 1 < units.count ? units[index + 1] : 0
            let afterNext = index + 2 < units.count ? units[index + 2] : 0
            if unit == d, next == j, afterNext == i {
                substituted += [j, i]
                substitutedTokens += [tokens[index], tokens[index + 1]]
                index += 3
                continue
            }
            if unit == d, next == z, afterNext == u {
                substituted += [z, u]
                substitutedTokens += [tokens[index], tokens[index + 1]]
                index += 3
                continue
            }
            if unit == d, next == i {
                substituted += [j, i]
                substitutedTokens += [tokens[index], tokens[index + 1]]
                index += 2
                continue
            }
            if unit == d, next == u {
                substituted += [z, u]
                substitutedTokens += [tokens[index], tokens[index + 1]]
                index += 2
                continue
            }
            if unit == w, next == o {
                substituted.append(o)
                substitutedTokens.append(tokens[index])
                index += 2
                continue
            }
            substituted.append(unit)
            substitutedTokens.append(tokens[index])
            index += 1
        }

        // Pass 2: long vowels (ou, oo, uu, aa, ii, ee, ei) and doubled consonants.
        var folded: [UInt32] = []
        var foldedTokens: [Int] = []
        folded.reserveCapacity(substituted.count)
        foldedTokens.reserveCapacity(substituted.count)
        for (position, unit) in substituted.enumerated() {
            if let last = folded.last {
                if isASCIILetter(unit), !isVowel(unit), unit == last { continue }
                if isVowel(last), isVowel(unit), collapses(last, unit) { continue }
            }
            folded.append(unit)
            foldedTokens.append(substitutedTokens[position])
        }
        return (folded, foldedTokens)
    }

    private static func collapses(_ first: UInt32, _ second: UInt32) -> Bool {
        let a: UInt32 = 0x61, e: UInt32 = 0x65, i: UInt32 = 0x69, o: UInt32 = 0x6F, u: UInt32 = 0x75
        switch (first, second) {
        case (o, u), (o, o), (u, u), (a, a), (i, i), (e, e), (e, i): return true
        default: return false
        }
    }

    /// The comparison units of one word: letters and digits only, lowercased, no
    /// diacritics, no apostrophes, hyphens, tildes or prolonged-sound marks.
    static func comparisonScalars(of text: String) -> [UInt32] {
        let folded = text
            .precomposedStringWithCompatibilityMapping
            .lowercased()
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        var result: [UInt32] = []
        for scalar in folded.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                result.append(scalar.value)
            case .modifierLetter:
                // ー and similar marks carry no sound of their own here.
                continue
            default:
                continue
            }
        }
        return result
    }

    static func isLatinOrDigits(_ text: String) -> Bool {
        var sawLetterOrDigit = false
        for scalar in text.precomposedStringWithCompatibilityMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter:
                // Latin letters, with or without diacritics.
                guard scalar.value < 0x0250 || (0x1E00...0x1EFF).contains(scalar.value) else { return false }
                sawLetterOrDigit = true
            case .decimalNumber:
                sawLetterOrDigit = true
            case .otherLetter, .modifierLetter, .letterNumber, .otherNumber:
                return false
            default:
                continue
            }
        }
        return sawLetterOrDigit
    }
}

#if canImport(Darwin)
import CoreFoundation

/// The reading on Apple platforms: `CFStringTokenizer` splits the text into words
/// in the source language and gives each its Latin transcription (romaji, pinyin,
/// romanized Hangul); Latin words are kept as written.
public struct TokenizerLyricsReadingNormalizer: LyricsReadingNormalizing {
    public let algorithmVersion = 1

    public init() {}

    public func reading(of text: String, languageCode: String?) -> LyricsReading {
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else { return LyricsReading(text: text, units: [], unitTokens: [], tokens: []) }
        let cfText = text as CFString
        let locale = Locale(identifier: Self.tokenizerLocale(for: languageCode, text: text)) as CFLocale
        guard let tokenizer = CFStringTokenizerCreate(
            nil, cfText, CFRangeMake(0, length), kCFStringTokenizerUnitWord, locale
        ) else {
            return LyricsReading(text: text, units: [], unitTokens: [], tokens: [])
        }
        var rawUnits: [UInt32] = []
        var rawTokens: [Int] = []
        var tokens: [LyricsReading.Token] = []
        var tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while tokenType != [] {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            if range.location != kCFNotFound, range.length > 0 {
                let word = nsText.substring(with: NSRange(location: range.location, length: range.length))
                let isLatin = LyricsRomajiFolding.isLatinOrDigits(word)
                let spoken: String
                if isLatin {
                    // Apple's Japanese transcription would turn "Hello" into "harō".
                    spoken = word
                } else if let transcription = CFStringTokenizerCopyCurrentTokenAttribute(
                    tokenizer, kCFStringTokenizerAttributeLatinTranscription
                ) as? String, !LyricsRomajiFolding.comparisonScalars(of: transcription).isEmpty {
                    spoken = transcription
                } else {
                    spoken = word.applyingTransform(.toLatin, reverse: false) ?? word
                }
                let scalars = LyricsRomajiFolding.comparisonScalars(of: spoken)
                let tokenIndex = tokens.count
                tokens.append(LyricsReading.Token(
                    utf16Range: range.location..<(range.location + range.length),
                    unitRange: 0..<0,
                    isLatin: isLatin
                ))
                rawUnits += scalars
                rawTokens += Array(repeating: tokenIndex, count: scalars.count)
            }
            tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }
        let folded = LyricsRomajiFolding.fold(units: rawUnits, tokens: rawTokens)
        // Each word's units after folding (a word can lose all of them).
        var lower = Array(repeating: Int.max, count: tokens.count)
        var upper = Array(repeating: Int.min, count: tokens.count)
        for (position, token) in folded.tokens.enumerated() {
            lower[token] = min(lower[token], position)
            upper[token] = max(upper[token], position + 1)
        }
        for index in tokens.indices {
            if lower[index] <= upper[index], lower[index] != Int.max {
                tokens[index].unitRange = lower[index]..<upper[index]
            } else {
                // Points at where the word would be, so ranges stay ordered.
                let before = tokens[..<index].last(where: { !$0.unitRange.isEmpty })?.unitRange.upperBound ?? 0
                tokens[index].unitRange = before..<before
            }
        }
        return LyricsReading(text: text, units: folded.units, unitTokens: folded.tokens, tokens: tokens)
    }

    static func tokenizerLocale(for languageCode: String?, text: String) -> String {
        let code = (languageCode ?? "").lowercased()
        if code.hasPrefix("ja") { return "ja" }
        if code.hasPrefix("zh") || code.hasPrefix("yue") || code.hasPrefix("cmn") { return "zh" }
        if code.hasPrefix("ko") { return "ko" }
        if !code.isEmpty, code != "auto", code != "unknown" { return "en" }
        // No language: tell by the script.
        var sawHan = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF: return "ja"
            case 0xAC00...0xD7AF, 0x1100...0x11FF: return "ko"
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: sawHan = true
            default: continue
            }
        }
        return sawHan ? "zh" : "en"
    }
}
#endif
