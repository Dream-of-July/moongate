import Foundation

/// How a subtitle looks on a video: the single source of truth for the burned
/// ASS (`FFmpegBurner.makeASS`) and for soft subtitles drawn by the app.
///
/// Units are ASS script units on a canvas `playResY` (288) high with the video's
/// aspect ratio; `points(_:renderedHeight:)` converts them for a picture drawn at
/// any size. Sizes are tuned as a fixed share of the picture height: in 16:9 the
/// translation is 13/288 (~4.5 %) and the original 80 % of that. Lines are wrapped
/// only when they really do not fit, leaving about 2.5 % of the width each side.
public struct SubtitleLayout: Equatable, Sendable {
    public static let scriptHeight = 288
    /// Translation font size at 16:9 and scale 1.
    static let baseTranslationSize = 13
    /// The original is always 80 % of the translation size.
    static let originalSizeRatio = 0.8
    /// ASS alpha of an original under a translation: round((1 - 0.8) * 255) = 0x33.
    /// Applies to fill and outline.
    public static let originalAlphaHex = "33"
    /// ASS alpha of the main fill: round((1 - 0.96) * 255) = 0x0A. The black
    /// outline stays opaque for legibility.
    public static let translationAlphaHex = "0A"
    public static let outlineWidth = 1.0
    public static let shadowDepth = 0.0
    /// Bottom-centre (2) or top-centre (8), as in ASS numpad alignment.
    public static let bottomAlignment = 2
    public static let topAlignment = 8

    public static var fontName: String {
        #if os(Windows)
        return "Microsoft YaHei"
        #else
        return "PingFang SC"
        #endif
    }

    public let playResX: Int
    public let playResY = SubtitleLayout.scriptHeight
    /// Translation (and plain single-language) size.
    public let chineseSize: Int
    public let originalSize: Int
    public let marginH: Int
    public let marginV: Int
    /// Characters per line for Chinese lines; nil leaves wrapping to the renderer.
    public let cjkWrapCapacity: Int?
    /// Characters per line for a Japanese or Korean original (smaller size).
    public let originalCJKWrapCapacity: Int?
    /// Characters per line for a Latin-script original, wrapped at word breaks.
    public let latinWrapCapacity: Int?
    /// Characters per line for a Latin-script translation (non-Chinese target).
    /// Not used by the burned ASS, whose translations are Chinese.
    public let translationLatinWrapCapacity: Int?
    /// ASS numpad alignment: 2 bottom-centre, 8 top-centre.
    public let alignment: Int
    /// Fill colour as ASS BGR hex without alpha ("FFFFFF" white, "00FFFF" yellow).
    /// The outline is always black.
    public let primaryColorBGRHex: String

    public init(
        aspect: Double,
        fontScale: Double = 1.0,
        alignment: Int = SubtitleLayout.bottomAlignment,
        primaryColorBGRHex: String = "FFFFFF"
    ) {
        self.alignment = alignment
        self.primaryColorBGRHex = primaryColorBGRHex
        let safeAspect = aspect.isFinite && aspect > 0.1 ? min(aspect, 4.0) : 16.0 / 9.0
        // Script canvas has the video's proportions (even width) so horizontal
        // margins and font sizes are not stretched.
        playResX = max(120, Int((288.0 * safeAspect / 2).rounded()) * 2)
        let baseChineseSize: Int
        if safeAspect >= 1 {
            baseChineseSize = Self.baseTranslationSize
        } else {
            let scale = (safeAspect / (16.0 / 9.0)).squareRoot()
            baseChineseSize = max(8, Int((Double(Self.baseTranslationSize) * scale).rounded()))
        }
        // User size step multiplies the aspect adaptation, never below 8.
        let safeFontScale = fontScale.isFinite && fontScale > 0 ? fontScale : 1.0
        chineseSize = max(8, Int((Double(baseChineseSize) * safeFontScale).rounded()))
        originalSize = max(6, Int((Double(chineseSize) * Self.originalSizeRatio).rounded()))
        marginV = 20
        marginH = max(5, Int((Double(playResX) * 0.025).rounded()))
        let usableWidth = Double(playResX - marginH * 2)
        // CJK glyphs are about 1 em wide.
        let cjkCapacity = Int(usableWidth / Double(max(chineseSize, 1)))
        cjkWrapCapacity = cjkCapacity >= 6 ? cjkCapacity : nil
        let originalCJK = Int(usableWidth / Double(max(originalSize, 1)))
        originalCJKWrapCapacity = originalCJK >= 6 ? originalCJK : nil
        // Latin glyphs average about 0.55 em (conservative, includes capitals and
        // spaces). WrapStyle 2 has no renderer fallback, so stay on the safe side.
        let latinCapacity = Int(usableWidth / (Double(originalSize) * 0.55))
        latinWrapCapacity = latinCapacity >= 12 ? latinCapacity : nil
        let translationLatin = Int(usableWidth / (Double(chineseSize) * 0.55))
        translationLatinWrapCapacity = translationLatin >= 12 ? translationLatin : nil
    }

    /// Layout for a picture of `width` × `height` pixels; an unknown size uses 16:9,
    /// as the burner does when ffprobe reports none.
    public init(
        videoWidth: Double?,
        videoHeight: Double?,
        fontScale: Double = 1.0,
        alignment: Int = SubtitleLayout.bottomAlignment,
        primaryColorBGRHex: String = "FFFFFF"
    ) {
        let aspect: Double
        if let videoWidth, let videoHeight, videoWidth > 0, videoHeight > 0 {
            aspect = videoWidth / videoHeight
        } else {
            aspect = 16.0 / 9.0
        }
        self.init(aspect: aspect, fontScale: fontScale, alignment: alignment, primaryColorBGRHex: primaryColorBGRHex)
    }

    // MARK: Lines

    public enum LineRole: String, Sendable, Equatable {
        case translation
        case original
    }

    public struct Line: Equatable, Sendable {
        public let role: LineRole
        public let text: String
        public let fontName: String
        /// Font size in script units (see `points(_:renderedHeight:)`).
        public let size: Int
        public let fillOpacity: Double
        public let outlineOpacity: Double
        public let outlineWidth: Double
    }

    /// Lines for a cue with known roles, top to bottom: translation above the
    /// original. Pass nil (or empty) for a language that is not shown.
    public func lines(translation: String?, original: String?) -> [Line] {
        let translationLines = Self.splitLines(translation ?? "").flatMap { line -> [String] in
            if Self.containsCJK(line) {
                guard let capacity = cjkWrapCapacity else { return [line] }
                return Self.wrapCJKLine(line, capacity: capacity)
            }
            guard let capacity = translationLatinWrapCapacity else { return [line] }
            return Self.wrapLatinLine(line, capacity: capacity)
        }
        let originalLines = wrapOriginalLines(Self.splitLines(original ?? ""))
        return compose(translation: translationLines, original: originalLines)
    }

    /// Lines for one burned cue whose roles are not stored: a simplified-Chinese
    /// line is the translation, anything else the original. This is exactly the
    /// rule `makeASS` has always used; `rawLines` are trimmed, non-empty lines.
    func burnedLines(_ rawLines: [String]) -> [Line] {
        let translationLines = rawLines.filter(Self.isSimplifiedChineseLine)
            .flatMap { line -> [String] in
                guard let capacity = cjkWrapCapacity else { return [line] }
                return Self.wrapCJKLine(line, capacity: capacity)
            }
        // Source SRTs often break one sentence over several lines: join, then rewrap.
        let otherLines = wrapOriginalLines(rawLines.filter { !Self.isSimplifiedChineseLine($0) })
        return compose(translation: translationLines, original: otherLines)
    }

    private func compose(translation: [String], original: [String]) -> [Line] {
        let mainOpacity = Self.opacity(alphaHex: Self.translationAlphaHex)
        let underOpacity = Self.opacity(alphaHex: Self.originalAlphaHex)
        let translationLines = translation.map {
            Line(role: .translation, text: $0, fontName: Self.fontName, size: chineseSize,
                 fillOpacity: mainOpacity, outlineOpacity: 1, outlineWidth: Self.outlineWidth)
        }
        // Under a translation the whole original (fill and outline) fades to 80 %;
        // alone it keeps the main style and only gets the smaller size.
        let isUnder = !translation.isEmpty
        let originalLines = original.map {
            Line(role: .original, text: $0, fontName: Self.fontName, size: originalSize,
                 fillOpacity: isUnder ? underOpacity : mainOpacity,
                 outlineOpacity: isUnder ? underOpacity : 1,
                 outlineWidth: Self.outlineWidth)
        }
        return translationLines + originalLines
    }

    /// Script units to points for a picture drawn `renderedHeight` points high.
    /// Outline and margins scale the same way (ScaledBorderAndShadow).
    public func points(_ scriptUnits: Double, renderedHeight: Double) -> Double {
        guard renderedHeight.isFinite, renderedHeight > 0 else { return 0 }
        return scriptUnits * renderedHeight / Double(playResY)
    }

    static func opacity(alphaHex: String) -> Double {
        1 - Double(Int(alphaHex, radix: 16) ?? 0) / 255
    }

    static func splitLines(_ text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: Wrapping

    /// Wraps an original (not simplified Chinese): Japanese/Korean by character,
    /// Latin scripts by word. Fragments are joined first, then rewrapped.
    func wrapOriginalLines(_ rawLines: [String]) -> [String] {
        guard !rawLines.isEmpty else { return [] }
        let isCJKText = rawLines.contains { Self.hasKana($0) || Self.hasHangul($0) || Self.hasHan($0) }
        if isCJKText {
            let joined = rawLines.joined()
            guard let capacity = originalCJKWrapCapacity else { return [joined] }
            return Self.wrapCJKLine(joined, capacity: capacity)
        }
        let joined = rawLines.joined(separator: " ")
        guard let capacity = latinWrapCapacity else { return [joined] }
        return Self.wrapLatinLine(joined, capacity: capacity)
    }

    /// Balanced wrap of an over-long CJK line: fewest lines, similar lengths.
    /// Breaks after punctuation, then at spaces, then between CJK characters,
    /// never inside a Latin word or number.
    static func wrapCJKLine(_ line: String, capacity: Int) -> [String] {
        let chars = Array(line)
        guard capacity >= 6, chars.count > capacity else { return [line] }
        let lineCount = Int((Double(chars.count) / Double(capacity)).rounded(.up))
        let target = Int((Double(chars.count) / Double(lineCount)).rounded(.up))
        var result: [String] = []
        var start = 0
        while chars.count - start > capacity {
            let idealEnd = min(start + target, chars.count - 1)
            // Search 6 characters either side of the ideal break, never past capacity;
            // within a class the break closest to ideal wins.
            let low = max(start + 1, idealEnd - 6)
            let high = min(start + capacity, min(idealEnd + 6, chars.count - 1))
            var bestPunct: Int?
            var bestSpace: Int?
            var bestCJKBoundary: Int?
            func better(_ current: Int?, _ candidate: Int) -> Int {
                guard let current else { return candidate }
                return abs(candidate - idealEnd) < abs(current - idealEnd) ? candidate : current
            }
            for i in low...high {
                let prev = chars[i - 1]
                if Self.cjkBreakAfter.contains(prev) {
                    bestPunct = better(bestPunct, i)
                } else if prev == " " || chars[i] == " " {
                    bestSpace = better(bestSpace, i)
                } else if isCJKChar(prev) || isCJKChar(chars[i]) {
                    bestCJKBoundary = better(bestCJKBoundary, i)
                }
            }
            let cut = bestPunct ?? bestSpace ?? bestCJKBoundary ?? idealEnd
            let piece = String(chars[start..<cut]).trimmingCharacters(in: .whitespaces)
            if !piece.isEmpty { result.append(piece) }
            start = cut
            while start < chars.count, chars[start] == " " { start += 1 }
        }
        let last = String(chars[start...]).trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { result.append(last) }
        return result.isEmpty ? [line] : result
    }

    /// Punctuation a line may end with.
    private static let cjkBreakAfter: Set<Character> = [
        "，", "。", "！", "？", "、", "；", "：", "…", ",", ".", "!", "?", ";", ":",
    ]

    /// Word wrap for Latin text, only when over capacity, with balanced lines so
    /// the last line is not left with one or two words.
    static func wrapLatinLine(_ line: String, capacity: Int) -> [String] {
        let collapsed = line.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            .map(String.init)
        guard capacity >= 12, !collapsed.isEmpty else { return [line] }
        let fullText = collapsed.joined(separator: " ")
        guard fullText.count > capacity else { return [fullText] }
        let lineCount = max(1, Int((Double(fullText.count) / Double(capacity)).rounded(.up)))
        let target = min(capacity, Int((Double(fullText.count) / Double(lineCount)).rounded(.up)))
        var result: [String] = []
        var current = ""
        for word in collapsed {
            if current.isEmpty {
                current = word
                continue
            }
            let candidate = current + " " + word
            if candidate.count > capacity || (candidate.count > target && result.count < lineCount - 1) {
                result.append(current)
                current = word
            } else {
                current = candidate
            }
        }
        if !current.isEmpty { result.append(current) }
        return result.isEmpty ? [fullText] : result
    }

    // MARK: Script detection

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isCJKScalar)
    }

    static func isCJKChar(_ character: Character) -> Bool {
        character.unicodeScalars.contains(where: isCJKScalar)
    }

    static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value)        // CJK unified ideographs
            || (0x3400...0x4DBF).contains(scalar.value) // extension A
            || (0x3040...0x30FF).contains(scalar.value) // kana
            || (0xAC00...0xD7AF).contains(scalar.value) // hangul syllables
    }

    static func hasKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
    }

    static func hasHangul(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0xAC00...0xD7AF).contains($0.value) || (0x1100...0x11FF).contains($0.value)
        }
    }

    static func hasHan(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
        }
    }

    /// A Chinese translation line: has Han characters and no kana or hangul, so a
    /// Japanese or Korean original (also in the CJK blocks) is not mistaken for it.
    public static func isSimplifiedChineseLine(_ text: String) -> Bool {
        hasHan(text) && !hasKana(text) && !hasHangul(text)
    }
}
