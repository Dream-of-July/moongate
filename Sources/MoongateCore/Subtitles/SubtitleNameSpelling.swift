import Foundation

/// Names spelled the way the video's own information spells them (YOASOBI, Ayase, ikura),
/// in the recognized line and in its translation.
///
/// Recognition writes a name as it hears it: 「あやせ」「綾瀬」, 「夜遊び」 for YOASOBI,
/// 「イクラ」, or Latin letters split apart ("YO AS O BI"). The title, the channel and the
/// description say how the name is really written. Only names found there are ever
/// used, and only Latin-script ones: a Japanese word in the title shares its reading
/// with too many ordinary words (解説 / 開設) to be a safe target. Nothing is invented.
///
/// Two strengths of evidence:
/// - A name in the title or channel replaces a recognized word that reads the same
///   when that word is written in hiragana or kanji (the way recognition writes a name
///   it does not know), before the lines are translated.
/// - Every other match (a katakana word, which is just as often a loanword such as
///   ビデオ for "Video"; any name only the description has) is replaced only in a line
///   whose translation already uses that name. The translator, which reads the whole
///   sentence, tells いくら the name from いくら "how much".
/// Latin forms that only differ by spacing or case ("YO AS O BI", "D TM", "yoasobi")
/// are always joined to the video's spelling.
///
/// Pure apart from the reading normalizer, which is injectable; deterministic.
public enum SubtitleNameSpelling {
    public struct Name: Equatable, Sendable {
        /// As the video's information writes it.
        public let spelling: String
        /// Found in the title or the channel (stronger than the description alone).
        public let fromTitleOrChannel: Bool
        /// The folded reading the recognized words are compared with.
        let key: [UInt32]
    }

    /// A name and the other spellings of it the transcript uses.
    public struct Variants: Equatable, Sendable {
        public let name: Name
        /// In order of first appearance.
        public var spellings: [String]
    }

    /// A recognized word or word group that reads as a name.
    struct Match: Equatable {
        let utf16Range: Range<Int>
        let name: Name
        let text: String
        let script: Script
    }

    enum Script: Equatable {
        /// Hiragana or kanji, possibly with kana endings (綾瀬, あやせ, 夜遊び).
        case phonetic
        /// Katakana only (イクラ, ビデオ).
        case katakana
    }

    /// Names shorter than this (in folded reading units) are not looked for by reading:
    /// "DTM" or "OK" would match too many short words.
    static let minimumReadingLength = 4
    /// A match covers at most this many recognized words (よ + あそび).
    static let maximumWordsPerMatch = 3
    /// After a hiragana word, these start a degree or quantity phrase (いくらでも,
    /// いくらか, いくらぐらい): the word is the ordinary one, not a name.
    static let ordinaryWordContinuations = ["でも", "か", "ぐらい", "くらい", "なんでも", "何でも", "なんか", "何か"]

    // MARK: - Names from the video information

    /// Latin-script words of the title, channel and description, title and channel first;
    /// one spelling per word (the first one seen), web addresses left out.
    public static func names(title: String?, channel: String?, description: String?) -> [Name] {
        var result: [Name] = []
        var seen: Set<String> = []
        func add(_ text: String?, strong: Bool) {
            guard let text, !text.isEmpty else { return }
            for word in latinWords(in: withoutAddresses(text)) {
                let lower = word.lowercased()
                guard seen.insert(lower).inserted else { continue }
                result.append(Name(spelling: word, fromTitleOrChannel: strong, key: readingKey(ofLatin: word)))
            }
        }
        add(title, strong: true)
        add(channel, strong: true)
        add(description, strong: false)
        return result
    }

    /// Runs of ASCII letters and digits that start with a letter and have at least two
    /// characters ("YOASOBI", "KILLA", "DTM", "ikura").
    static func latinWords(in text: String) -> [String] {
        var words: [String] = []
        var current = ""
        func flush() {
            if current.count >= 2, current.first?.isLetter == true { words.append(current) }
            current = ""
        }
        for character in text {
            if character.isASCII, character.isLetter || character.isNumber {
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        return words
    }

    private static func withoutAddresses(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace })
            .filter { word in
                let lower = word.lowercased()
                return !(lower.contains("://") || lower.hasPrefix("www.") || lower.contains("@") || lower.contains(".com")
                    || lower.contains(".jp") || lower.contains(".net") || lower.contains(".org"))
            }
            .joined(separator: " ")
    }

    /// The folded reading of a Latin name: like the transcript's romaji, with l read as r
    /// and v as b (KILLA and キラ, Valentine and バレンタイン).
    static func readingKey(ofLatin name: String) -> [UInt32] {
        let scalars = LyricsRomajiFolding.comparisonScalars(of: name).map(japaneseConsonant)
        return LyricsRomajiFolding.fold(units: scalars, tokens: Array(repeating: 0, count: scalars.count)).units
    }

    private static func japaneseConsonant(_ scalar: UInt32) -> UInt32 {
        switch scalar {
        case 0x6C: return 0x72 // l -> r
        case 0x76: return 0x62 // v -> b
        default: return scalar
        }
    }

    // MARK: - Latin spellings

    /// Joins a name that recognition split into Latin pieces ("YO AS O BI", "D TM") and fixes
    /// the case of a name written in other letters ("yoasobi"), for names with two or more
    /// capitals; other Latin words are left alone.
    public static func unifyLatinSpellings(_ text: String, names: [Name]) -> String {
        guard !names.isEmpty, text.unicodeScalars.contains(where: { $0.isASCII && $0.properties.isAlphabetic }) else {
            return text
        }
        var byLowercase: [String: Name] = [:]
        for name in names where byLowercase[name.spelling.lowercased()] == nil {
            byLowercase[name.spelling.lowercased()] = name
        }
        let pieces = latinPieces(of: text)
        var output = ""
        var index = 0
        while index < pieces.count {
            let piece = pieces[index]
            guard piece.isWord else {
                output += piece.text
                index += 1
                continue
            }
            // The longest run of space-separated words that spells a name.
            var joined: (end: Int, name: Name)?
            var spelled = piece.text.lowercased()
            var cursor = index
            while cursor + 2 < pieces.count, pieces[cursor + 1].isSingleSpace, pieces[cursor + 2].isWord {
                cursor += 2
                spelled += pieces[cursor].text.lowercased()
                if let name = byLowercase[spelled] { joined = (cursor, name) }
                if spelled.count > 40 { break }
            }
            if let joined {
                output += joined.name.spelling
                index = joined.end + 1
                continue
            }
            if let name = byLowercase[piece.text.lowercased()], name.spelling != piece.text,
               name.spelling.filter(\.isUppercase).count >= 2 {
                output += name.spelling
            } else {
                output += piece.text
            }
            index += 1
        }
        return output
    }

    private struct LatinPiece {
        let text: String
        let isWord: Bool
        var isSingleSpace: Bool { text == " " }
    }

    private static func latinPieces(of text: String) -> [LatinPiece] {
        var pieces: [LatinPiece] = []
        var current = ""
        var currentIsWord = false
        for character in text {
            let isWordCharacter = character.isASCII && (character.isLetter || character.isNumber)
            if !current.isEmpty, isWordCharacter != currentIsWord {
                pieces.append(LatinPiece(text: current, isWord: currentIsWord))
                current = ""
            }
            current.append(character)
            currentIsWord = isWordCharacter
        }
        if !current.isEmpty { pieces.append(LatinPiece(text: current, isWord: currentIsWord)) }
        return pieces
    }

    // MARK: - Spellings by reading

    /// Recognized words (one to three in a row, never part of a word) that read exactly as
    /// one of `names`, left to right, longest first, not overlapping.
    static func readingMatches(
        in text: String,
        names: [Name],
        normalizer: any LyricsReadingNormalizing
    ) -> [Match] {
        let searchable = names.filter { $0.key.count >= minimumReadingLength }
        guard !searchable.isEmpty, containsJapanese(text) else { return [] }
        var byKey: [[UInt32]: Name] = [:]
        for name in searchable where byKey[name.key] == nil { byKey[name.key] = name }
        let reading = normalizer.reading(of: text, languageCode: "ja")
        let tokens = reading.tokens
        let utf16 = Array(text.utf16)
        var matches: [Match] = []
        var index = 0
        while index < tokens.count {
            var found: Match?
            let longest = min(tokens.count - 1, index + maximumWordsPerMatch - 1)
            var last = longest
            while last >= index {
                if let match = match(tokens: index...last, reading: reading, utf16: utf16, byKey: byKey) {
                    found = match
                    break
                }
                last -= 1
            }
            if let found {
                matches.append(found)
                index = last + 1
            } else {
                index += 1
            }
        }
        return matches
    }

    private static func match(
        tokens span: ClosedRange<Int>,
        reading: LyricsReading,
        utf16: [UInt16],
        byKey: [[UInt32]: Name]
    ) -> Match? {
        let tokens = reading.tokens
        // Whole recognized words written next to each other, none of them Latin.
        for position in span {
            // Every word must be heard in the name: a particle whose sound folds into the word
            // before it (ビデオ + を reads "bideo") is not part of the name.
            if tokens[position].isLatin || tokens[position].unitRange.isEmpty { return nil }
            if position > span.lowerBound, tokens[position - 1].utf16Range.upperBound != tokens[position].utf16Range.lowerBound {
                return nil
            }
        }
        let lower = tokens[span.lowerBound].unitRange.lowerBound
        let upper = tokens[span.upperBound].unitRange.upperBound
        guard lower < upper, upper <= reading.units.count else { return nil }
        let key = reading.units[lower..<upper].map(japaneseConsonant)
        guard let name = byKey[key] else { return nil }
        let range = tokens[span.lowerBound].utf16Range.lowerBound..<tokens[span.upperBound].utf16Range.upperBound
        let text = String(decoding: utf16[range], as: UTF16.self)
        guard let script = script(of: text) else { return nil }
        if script == .phonetic, isHiraganaOnly(text) {
            let rest = String(decoding: utf16[range.upperBound...], as: UTF16.self)
            if ordinaryWordContinuations.contains(where: { rest.hasPrefix($0) }) { return nil }
        }
        return Match(utf16Range: range, name: name, text: text, script: script)
    }

    /// nil for text that is not Japanese (no kana and no kanji).
    private static func script(of text: String) -> Script? {
        var sawKatakana = false
        var sawOther = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x30A0...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F:
                sawKatakana = true
            case 0x3040...0x309F, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x3005:
                sawOther = true
            default:
                continue
            }
        }
        if sawOther { return .phonetic }
        return sawKatakana ? .katakana : nil
    }

    private static func isHiraganaOnly(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { (0x3040...0x309F).contains($0.value) }
    }

    private static func containsJapanese(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF: return true
            default: return false
            }
        }
    }

    // MARK: - Applying

    /// The recognized line before it is translated: Latin spellings joined, and words
    /// that read as a title or channel name (in hiragana or kanji) replaced.
    public static func unifyBeforeTranslation(
        _ text: String,
        names: [Name],
        normalizer: (any LyricsReadingNormalizing)?
    ) -> String {
        let latin = unifyLatinSpellings(text, names: names)
        guard let normalizer else { return latin }
        let strong = names.filter(\.fromTitleOrChannel)
        let matches = readingMatches(in: latin, names: strong, normalizer: normalizer)
            .filter { $0.script == .phonetic }
        return replacing(matches, in: latin)
    }

    /// The recognized line once its translation is known: every other word that reads as a
    /// name is replaced when the translation of the same line uses that name.
    ///
    /// A spelling the transcript uses for that name elsewhere (`variants`) is replaced too,
    /// where the system's word breaks miss it here (「コンポザあやせ」).
    public static func unifyAfterTranslation(
        source: String,
        translation: String?,
        names: [Name],
        variants: [Variants] = [],
        normalizer: (any LyricsReadingNormalizing)?
    ) -> String {
        let source = unifyLatinSpellings(source, names: names)
        guard let normalizer else { return source }
        let used = translation.map { lowercasedLatinWords(of: $0) } ?? []
        let accepted = readingMatches(in: source, names: names, normalizer: normalizer).filter { match in
            (match.script == .phonetic && match.name.fromTitleOrChannel)
                || used.contains(match.name.spelling.lowercased())
        }
        var text = replacing(accepted, in: source)
        let spellings = variants
            .filter { used.contains($0.name.spelling.lowercased()) }
            .flatMap { entry in entry.spellings.map { (spelling: $0, name: entry.name.spelling) } }
            .filter { $0.spelling.count >= 2 && latinWords(in: $0.spelling).isEmpty }
            .sorted { $0.spelling.count > $1.spelling.count }
        for entry in spellings where text.contains(entry.spelling) {
            text = replacingAll(entry.spelling, with: entry.name, in: text)
        }
        return text
    }

    /// A translated line with the video's spellings: Latin pieces joined, and any recognized
    /// spelling of a name the translator copied ("《夜遊び》", "イクラ") replaced. Only
    /// spellings with kana are replaced: a kanji-only one can be an ordinary Chinese word.
    ///
    /// A katakana word the translator copied that reads as a title or channel name (「キラ」
    /// for KILLA) is replaced as well: copied untranslated, it was taken for a name. The same
    /// word in the recognized line is left to `unifyAfterTranslation`, which then sees the
    /// name in the translation.
    public static func unifyTranslation(
        _ translation: String,
        names: [Name],
        variants: [Variants],
        normalizer: (any LyricsReadingNormalizing)? = nil
    ) -> String {
        var text = unifyLatinSpellings(translation, names: names)
        let replacements = variants
            .flatMap { entry in entry.spellings.map { (spelling: $0, name: entry.name.spelling) } }
            .filter { $0.spelling.count >= 2 && containsKana($0.spelling) }
            .sorted { $0.spelling.count > $1.spelling.count }
        for replacement in replacements where text.contains(replacement.spelling) {
            text = replacingAll(replacement.spelling, with: replacement.name, in: text)
        }
        guard let normalizer else { return text }
        let strong = names.filter(\.fromTitleOrChannel)
        guard !strong.isEmpty else { return text }
        for run in katakanaRuns(in: text).reversed() {
            let word = String(text[run])
            let matches = readingMatches(in: word, names: strong, normalizer: normalizer)
            guard matches.count == 1, matches[0].utf16Range == 0..<word.utf16.count else { continue }
            text.replaceSubrange(run, with: spaced(
                matches[0].name.spelling,
                after: run.lowerBound > text.startIndex ? text[text.index(before: run.lowerBound)] : nil,
                before: run.upperBound < text.endIndex ? text[run.upperBound] : nil
            ))
        }
        return text
    }

    /// `name` with a space on a side where it would otherwise run into a Latin letter or
    /// digit («キラあやせ» → «KILLA Ayase», not «KILLAAyase»).
    private static func spaced(_ name: String, after previous: Character?, before next: Character?) -> String {
        func isLatinOrDigit(_ character: Character?) -> Bool {
            guard let character else { return false }
            return character.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)) }
        }
        var result = name
        if isLatinOrDigit(name.first), isLatinOrDigit(previous) { result = " " + result }
        if isLatinOrDigit(name.last), isLatinOrDigit(next) { result += " " }
        return result
    }

    /// Every occurrence of `spelling` in `text` replaced with `name`, kept apart from Latin
    /// letters on either side.
    private static func replacingAll(_ spelling: String, with name: String, in text: String) -> String {
        var result = ""
        var rest = text[...]
        while let found = rest.range(of: spelling) {
            result += rest[..<found.lowerBound]
            let previous = result.last
            let next = found.upperBound < rest.endIndex ? rest[found.upperBound] : nil
            result += spaced(name, after: previous, before: next)
            rest = rest[found.upperBound...]
        }
        return result + rest
    }

    /// Words of two or more katakana (with ー), in order.
    private static func katakanaRuns(in text: String) -> [Range<String.Index>] {
        var runs: [Range<String.Index>] = []
        var start: String.Index?
        var count = 0
        var index = text.startIndex
        while index < text.endIndex {
            let isKatakana = text[index].unicodeScalars.allSatisfy { (0x30A1...0x30FA).contains($0.value) || $0.value == 0x30FC }
            if isKatakana {
                if start == nil { start = index; count = 0 }
                count += 1
            } else if let open = start {
                if count >= 2 { runs.append(open..<index) }
                start = nil
            }
            index = text.index(after: index)
        }
        if let open = start, count >= 2 { runs.append(open..<text.endIndex) }
        return runs
    }

    private static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0xFF66...0xFF9F).contains($0.value) }
    }

    private static func lowercasedLatinWords(of text: String) -> Set<String> {
        Set(latinWords(in: text).map { $0.lowercased() })
    }

    private static func replacing(_ matches: [Match], in text: String) -> String {
        guard !matches.isEmpty else { return text }
        var utf16 = Array(text.utf16)
        func character(at offset: Int) -> Character? {
            guard offset >= 0, offset < utf16.count, let scalar = Unicode.Scalar(UInt32(utf16[offset])) else { return nil }
            return Character(scalar)
        }
        for match in matches.sorted(by: { $0.utf16Range.lowerBound > $1.utf16Range.lowerBound }) {
            let name = spaced(
                match.name.spelling,
                after: character(at: match.utf16Range.lowerBound - 1),
                before: character(at: match.utf16Range.upperBound)
            )
            utf16.replaceSubrange(match.utf16Range, with: Array(name.utf16))
        }
        return String(decoding: utf16, as: UTF16.self)
    }

    // MARK: - For the translator

    /// The names the transcript actually uses, with the other spellings it uses for them,
    /// for the translation prompt. A name only matched by katakana words is left out: that
    /// is how loanwords are written, and listing "Video" would make the translator keep
    /// ビデオ in English.
    public static func variants(
        in texts: [String],
        names: [Name],
        normalizer: (any LyricsReadingNormalizing)?
    ) -> [Variants] {
        var byName: [String: Variants] = [:]
        var order: [String] = []
        var qualifies: Set<String> = []
        func note(_ name: Name, spelling: String?, qualifying: Bool) {
            let key = name.spelling.lowercased()
            if byName[key] == nil {
                byName[key] = Variants(name: name, spellings: [])
                order.append(key)
            }
            if let spelling, spelling != name.spelling, byName[key]?.spellings.contains(spelling) == false {
                byName[key]?.spellings.append(spelling)
            }
            if qualifying { qualifies.insert(key) }
        }
        var byLowercase: [String: Name] = [:]
        for name in names where byLowercase[name.spelling.lowercased()] == nil {
            byLowercase[name.spelling.lowercased()] = name
        }
        for text in texts {
            for word in latinWords(in: text) {
                if let name = byLowercase[word.lowercased()] { note(name, spelling: nil, qualifying: true) }
            }
            let joined = unifyLatinSpellings(text, names: names)
            if joined != text {
                for word in latinWords(in: joined) {
                    guard let name = byLowercase[word.lowercased()], !latinWords(in: text).contains(word) else { continue }
                    note(name, spelling: spacedSpelling(of: name, in: text), qualifying: true)
                }
            }
            guard let normalizer else { continue }
            for match in readingMatches(in: joined, names: names, normalizer: normalizer) {
                note(match.name, spelling: match.text, qualifying: match.script == .phonetic)
            }
        }
        return order.filter { qualifies.contains($0) }.compactMap { byName[$0] }
    }

    /// "YO AS O BI" for YOASOBI, as the line writes it.
    private static func spacedSpelling(of name: Name, in text: String) -> String? {
        let target = name.spelling.lowercased()
        let pieces = latinPieces(of: text)
        for start in pieces.indices where pieces[start].isWord {
            var spelled = pieces[start].text.lowercased()
            var cursor = start
            while cursor + 2 < pieces.count, pieces[cursor + 1].isSingleSpace, pieces[cursor + 2].isWord {
                cursor += 2
                spelled += pieces[cursor].text.lowercased()
                if spelled == target {
                    return pieces[start...cursor].map(\.text).joined()
                }
                if spelled.count >= target.count { break }
            }
        }
        return nil
    }
}

#if canImport(Darwin)
extension SubtitleNameSpelling {
    /// The system's Japanese word reader, or nil where there is none.
    public static var systemNormalizer: (any LyricsReadingNormalizing)? { TokenizerLyricsReadingNormalizer() }
}
#else
extension SubtitleNameSpelling {
    public static var systemNormalizer: (any LyricsReadingNormalizing)? { nil }
}
#endif
