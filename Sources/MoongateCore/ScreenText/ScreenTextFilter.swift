import Foundation

/// A tracked text and what the rules say about it. Nothing is ever dropped: a
/// text that is not worth translating stays, hidden, with the reason.
public struct ScreenTextCandidate: Sendable, Equatable {
    public var track: ScreenTextTrack
    /// nil when no rule speaks against the text.
    public var hiddenReason: ScreenTextDocument.Reason?
    public var vertical: Bool

    public init(track: ScreenTextTrack, hiddenReason: ScreenTextDocument.Reason? = nil, vertical: Bool = false) {
        self.track = track
        self.hiddenReason = hiddenReason
        self.vertical = vertical
    }

    public var isHidden: Bool { hiddenReason != nil }
}

/// The free rules that run before anything is sent to a translation service:
/// they mark what is clearly not worth translating.
public enum ScreenTextFilter {
    /// A line of speech, as (start, end, text) in the video's own language.
    public struct SpeechCue: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var text: String

        public init(start: Double, end: Double, text: String) {
            self.start = start
            self.end = end
            self.text = text
        }
    }

    public struct Context: Sendable, Equatable {
        /// Seconds; 0 when unknown (no text is then taken for a watermark).
        public var videoDuration: Double
        /// Picture width over height.
        public var aspect: Double
        /// Language codes such as "zh-Hans", "ja", "en".
        public var targetLanguage: String?
        public var sourceLanguage: String?
        public var speech: [SpeechCue]

        public init(
            videoDuration: Double,
            aspect: Double = 16.0 / 9.0,
            targetLanguage: String? = nil,
            sourceLanguage: String? = nil,
            speech: [SpeechCue] = []
        ) {
            self.videoDuration = videoDuration
            self.aspect = aspect
            self.targetLanguage = targetLanguage
            self.sourceLanguage = sourceLanguage
            self.speech = speech
        }
    }

    /// One candidate per track, in the same order. The first rule that applies
    /// gives the reason; the more telling reasons come first.
    public static func candidates(
        from tracks: [ScreenTextTrack],
        context: Context,
        constants: ScreenTextConstants = .standard
    ) -> [ScreenTextCandidate] {
        let inSubtitleBand = subtitleBandMembers(tracks, constants: constants)
        let watermarks = watermarkMembers(tracks, context: context, constants: constants)
            .union(brandingMembers(tracks, context: context, constants: constants))
        let speech = context.speech.map { (cue: $0, text: ScreenTextMetrics.normalized($0.text)) }

        return tracks.enumerated().map { index, track in
            let vertical = ScreenTextMetrics.isVertical(
                box: track.box, text: track.text, aspect: context.aspect, constants: constants
            )
            let glyphHeight = ScreenTextMetrics.glyphHeight(
                box: track.box, text: track.text, aspect: context.aspect, constants: constants
            )
            let reason: ScreenTextDocument.Reason?
            if watermarks.contains(index) {
                reason = .watermark
            } else if inSubtitleBand.contains(index)
                || repeatsSpeech(track, speech: speech, constants: constants) {
                reason = .duplicateOfSpeech
            } else if isInTargetLanguage(
                track.text, target: context.targetLanguage, source: context.sourceLanguage, constants: constants
            ) {
                reason = .alreadyTargetLanguage
            } else if isNotWords(track.text, constants: constants) {
                reason = .notWords
            } else if track.duration < constants.minimumDuration {
                reason = .tooShort
            } else if glyphHeight < constants.minimumGlyphHeight {
                reason = .tooSmall
            } else if track.drift.centre > constants.movingCentreDrift
                || track.drift.heightChange > constants.movingHeightChange {
                reason = .moving
            } else {
                reason = nil
            }
            return ScreenTextCandidate(track: track, hiddenReason: reason, vertical: vertical)
        }
    }

    // MARK: Speech

    static func repeatsSpeech(
        _ track: ScreenTextTrack,
        speech: [(cue: SpeechCue, text: [Character])],
        constants: ScreenTextConstants
    ) -> Bool {
        let text = ScreenTextMetrics.normalized(track.text)
        guard !text.isEmpty else { return false }
        return speech.contains { entry in
            entry.cue.start <= track.end + constants.speechWindow
                && entry.cue.end >= track.start - constants.speechWindow
                && ScreenTextMetrics.similarity(text, entry.text) >= constants.speechSimilarity
        }
    }

    /// Tracks of a band of burned-in subtitles: many different texts that
    /// follow each other at the same height.
    ///
    /// A text that stays far longer than a subtitle line (a caption or a mark
    /// at that height for much of the video) is neither counted nor taken for
    /// one, and does not hide the lines that come and go over it.
    static func subtitleBandMembers(_ tracks: [ScreenTextTrack], constants: ScreenTextConstants) -> Set<Int> {
        let lines = tracks.indices.filter { tracks[$0].duration <= constants.subtitleBandMaximumDuration }
        let byHeight = lines.sorted {
            tracks[$0].box.midY != tracks[$1].box.midY ? tracks[$0].box.midY < tracks[$1].box.midY : $0 < $1
        }
        var bands: [[Int]] = []
        var bandCentre = 0.0
        for index in byHeight {
            let centre = tracks[index].box.midY
            if var band = bands.last, abs(centre - bandCentre) <= constants.subtitleBandTolerance {
                band.append(index)
                bandCentre += (centre - bandCentre) / Double(band.count)
                bands[bands.count - 1] = band
            } else {
                bands.append([index])
                bandCentre = centre
            }
        }

        var members = Set<Int>()
        for band in bands where band.count >= constants.subtitleBandTextCount {
            // The most texts that follow each other: of texts that overlap,
            // the one that leaves first is taken.
            let inOrder = band.sorted {
                if tracks[$0].end != tracks[$1].end { return tracks[$0].end < tracks[$1].end }
                return tracks[$0].start != tracks[$1].start ? tracks[$0].start < tracks[$1].start : $0 < $1
            }
            var texts = Set<[Character]>()
            var previousEnd = -Double.infinity
            for index in inOrder {
                let track = tracks[index]
                guard track.start >= previousEnd - constants.subtitleBandOverlapSlack else { continue }
                previousEnd = track.end
                texts.insert(ScreenTextMetrics.normalized(track.text))
            }
            if texts.count >= constants.subtitleBandTextCount { members.formUnion(band) }
        }
        return members
    }

    // MARK: Watermarks

    /// Small texts near an edge that are there for a large part of the video.
    /// A watermark that scene cuts broke into several tracks is added up.
    static func watermarkMembers(
        _ tracks: [ScreenTextTrack],
        context: Context,
        constants: ScreenTextConstants
    ) -> Set<Int> {
        guard context.videoDuration.isFinite, context.videoDuration > 0 else { return [] }
        let possible = tracks.indices.filter { index in
            let track = tracks[index]
            let box = track.box
            let edgeDistance = min(box.midX, box.midY, 1 - box.midX, 1 - box.midY)
            let glyphHeight = ScreenTextMetrics.glyphHeight(
                box: box, text: track.text, aspect: context.aspect, constants: constants
            )
            return edgeDistance <= constants.watermarkEdgeDistance
                && glyphHeight < constants.watermarkMaximumGlyphHeight
        }
        let texts = possible.map { ScreenTextMetrics.normalized(tracks[$0].text) }
        var members = Set<Int>()
        for (position, index) in possible.enumerated() {
            var presence = 0.0
            for (otherPosition, other) in possible.enumerated() {
                guard other == index
                    || (tracks[index].box.intersectionOverUnion(tracks[other].box) >= constants.linkBoxIoU
                        && ScreenTextMetrics.similarity(texts[position], texts[otherPosition])
                            >= constants.linkTextSimilarity) else { continue }
                presence += tracks[other].duration
            }
            if presence >= constants.watermarkPresence * context.videoDuration { members.insert(index) }
        }
        return members
    }

    /// A show's or channel's own mark: a short text that comes back in the
    /// same place again and again over the video ("HUGE*" in a corner for most
    /// of a talk show), whatever its size. A text that is that mark plus a
    /// word is the show's name, but only while the mark itself is away (a
    /// text that only starts with it, "LIVE RESULTS" under a "LIVE" bug,
    /// shows beside it), and only where it takes the mark's place:
    /// - where the mark stands, in letters of about its size (the corner mark
    ///   grown by a word), or
    /// - as the title card the mark gives way to, right before it comes back
    ///   or right after it left ("HUGE* CONVERSATIONS" filling the picture
    ///   half a second before "HUGE*" is back in the corner).
    /// A content title elsewhere that happens to start with the mark, away
    /// from those moments, is left to the model. Marks and names are hidden
    /// as a logo; nothing is asked about them.
    static func brandingMembers(
        _ tracks: [ScreenTextTrack],
        context: Context,
        constants: ScreenTextConstants
    ) -> Set<Int> {
        guard context.videoDuration.isFinite, context.videoDuration > 0 else { return [] }
        let words = tracks.map { brandWords($0.text) }
        let short = tracks.indices.filter { index in
            let letters = words[index].joined().count
            return !words[index].isEmpty && words[index].count <= constants.brandingMaximumWords
                && letters >= constants.brandingMinimumCharacters && letters <= constants.brandingMaximumCharacters
        }
        var members = Set<Int>()
        // Each mark with the times it is on screen.
        var brands: [(words: [String], shown: [(start: Double, end: Double, box: ScreenTextBox, glyph: Double)])] = []
        func glyph(_ index: Int) -> Double {
            ScreenTextMetrics.glyphHeight(
                box: tracks[index].box, text: tracks[index].text, aspect: context.aspect, constants: constants
            )
        }
        for index in short {
            var appearances = 0
            var presence = 0.0
            for other in short
            where other == index
                || (tracks[index].box.intersectionOverUnion(tracks[other].box) >= constants.linkBoxIoU
                    && ScreenTextMetrics.similarity(tracks[index].text, tracks[other].text) >= constants.linkTextSimilarity) {
                appearances += 1
                presence += tracks[other].duration
            }
            guard appearances >= constants.brandingMinimumAppearances,
                  presence >= constants.brandingPresence * context.videoDuration else { continue }
            members.insert(index)
            let shown = (start: tracks[index].start, end: tracks[index].end, box: tracks[index].box, glyph: glyph(index))
            if let known = brands.firstIndex(where: { $0.words == words[index] }) {
                brands[known].shown.append(shown)
            } else {
                brands.append((words[index], [shown]))
            }
        }
        guard !brands.isEmpty else { return members }
        for index in tracks.indices where !members.contains(index) {
            let text = words[index]
            let track = tracks[index]
            let height = glyph(index)
            if brands.contains(where: { brand in
                text.count > brand.words.count && text.count <= brand.words.count + constants.brandingExtraWords
                    && Array(text.prefix(brand.words.count)) == brand.words
                    && !brand.shown.contains { $0.start < track.end && track.start < $0.end }
                    && takesTheMarksPlace(track, glyph: height, of: brand.shown, constants: constants)
            }) {
                members.insert(index)
            }
        }
        return members
    }

    /// Whether a text stands in for a mark seen at `shown`: where it stands
    /// in letters of about its size, or as the title card right before it
    /// comes back or right after it left (breaks shorter than
    /// `brandingAppearanceJoinGap` are not leaving).
    private static func takesTheMarksPlace(
        _ track: ScreenTextTrack,
        glyph: Double,
        of shown: [(start: Double, end: Double, box: ScreenTextBox, glyph: Double)],
        constants: ScreenTextConstants
    ) -> Bool {
        let inPlace = shown.contains { mark in
            let ratio = max(glyph, mark.glyph) / max(min(glyph, mark.glyph), 1e-9)
            return track.box.intersects(mark.box) && ratio <= constants.brandingVariantGlyphRatio
        }
        if inPlace { return true }
        // When the mark leaves and comes back is measured on its stays, not on
        // the pieces it is read in: a mark read with short breaks has not left.
        return stays(of: shown, joining: constants.brandingAppearanceJoinGap).contains { stay in
            let beforeReturn = stay.start - track.end
            let afterLeaving = track.start - stay.end
            return (beforeReturn >= 0 && beforeReturn <= constants.brandingTitleCardGap)
                || (afterLeaving >= 0 && afterLeaving <= constants.brandingTitleCardGap)
        }
    }

    /// The times a mark is on screen, with breaks shorter than `gap` joined.
    private static func stays(
        of shown: [(start: Double, end: Double, box: ScreenTextBox, glyph: Double)],
        joining gap: Double
    ) -> [(start: Double, end: Double)] {
        var stays: [(start: Double, end: Double)] = []
        for piece in shown.sorted(by: { $0.start < $1.start }) {
            if let last = stays.last, piece.start - last.end < gap {
                stays[stays.count - 1].end = max(last.end, piece.end)
            } else {
                stays.append((piece.start, piece.end))
            }
        }
        return stays
    }

    /// The words of a text in lower case, lines joined.
    private static func brandWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    // MARK: Content

    /// Mostly digits, punctuation and symbols, or nothing but links, account
    /// names and hashtags.
    static func isNotWords(_ text: String, constants: ScreenTextConstants = .standard) -> Bool {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return true }
        if tokens.allSatisfy(isLinkOrHandle) { return true }
        let characters = text.filter { !$0.isWhitespace }
        let nonWords = characters.filter { !$0.isLetter }.count
        return Double(nonWords) / Double(characters.count) >= constants.nonWordShare
    }

    static func isLinkOrHandle(_ token: String) -> Bool {
        let lower = token.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.") { return true }
        if (token.hasPrefix("@") || token.hasPrefix("#") || token.hasPrefix("＠") || token.hasPrefix("＃")),
           token.count > 1 {
            return true
        }
        return isBareDomain(token)
    }

    /// A host name with or without a path ("example.com/page", "bbc.co.uk",
    /// "x.ai"): labels of letters, digits and hyphens, ending in a country
    /// code or a common top-level domain, written in one case. Words run
    /// together at a dot are not one: "Mr.Smith", "St.Louis", "end.Next",
    /// "3.5mm", "e.g.".
    static func isBareDomain(_ token: String) -> Bool {
        let host = token.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ label in
            !label.isEmpty && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }), let last = labels.last, last.allSatisfy(\.isLetter) else { return false }
        // "Next" after a full stop starts a sentence; "COM" and "com" end an address.
        guard last == last.lowercased() || last == last.uppercased() else { return false }
        let ending = last.lowercased()
        return ending.count == 2 || commonTopLevelDomains.contains(ending)
    }

    /// Top-level domains longer than a country code that are seen on screen.
    static let commonTopLevelDomains: Set<String> = [
        "com", "net", "org", "edu", "gov", "mil", "int", "info", "biz", "name", "pro", "mobi", "asia",
        "app", "dev", "xyz", "top", "vip", "site", "online", "store", "shop", "tech", "blog", "news", "live",
        "art", "club", "design", "page", "cloud", "games", "link", "wiki", "studio", "media", "world",
        "network", "email", "space", "website", "fun", "icu", "one", "today", "life", "video", "music",
        "agency", "global", "group", "tools", "social", "money", "finance", "academy", "school", "travel",
    ]

    // MARK: Script

    enum Script: Hashable {
        case han, kana, hangul, latin, cyrillic, arabic, hebrew, greek, thai, devanagari
    }

    static func script(of scalar: Unicode.Scalar) -> Script? {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return .han
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: return .kana
        case 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F: return .hangul
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F, 0xFF21...0xFF3A, 0xFF41...0xFF5A: return .latin
        case 0x0400...0x052F: return .cyrillic
        case 0x0600...0x06FF, 0x0750...0x077F: return .arabic
        case 0x0590...0x05FF: return .hebrew
        case 0x0370...0x03FF: return .greek
        case 0x0E00...0x0E7F: return .thai
        case 0x0900...0x097F: return .devanagari
        default: return nil
        }
    }

    /// The scripts a language is written in, the telling one first; nil for a
    /// language this build has no rule for.
    static func scripts(ofLanguage code: String?) -> [Script]? {
        guard let code = code?.lowercased(), let language = code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        else { return nil }
        switch language {
        case "zh", "yue", "cmn": return [.han]
        case "ja": return [.kana, .han]
        case "ko": return [.hangul]
        case "ru", "uk", "bg", "sr", "be", "kk", "mk": return [.cyrillic]
        case "ar", "fa", "ur": return [.arabic]
        case "he": return [.hebrew]
        case "el": return [.greek]
        case "th": return [.thai]
        case "hi", "mr", "ne": return [.devanagari]
        case "en", "fr", "de", "es", "pt", "it", "nl", "sv", "da", "nb", "no", "fi", "pl", "cs", "tr", "vi", "id",
             "ms", "ro", "hu", "ca", "hr", "sk", "sl", "lt", "lv", "et", "tl", "sw":
            return [.latin]
        default: return nil
        }
    }

    /// Whether a viewer who reads the target language can already read `text`.
    ///
    /// Only the script is looked at, so the rule stays silent where a script
    /// does not tell languages apart: a Latin-script target is only assumed
    /// when the video's own language is written in another script.
    static func isInTargetLanguage(
        _ text: String,
        target: String?,
        source: String?,
        constants: ScreenTextConstants = .standard
    ) -> Bool {
        guard let targetScripts = scripts(ofLanguage: target), let telling = targetScripts.first else { return false }
        var counts: [Script: Int] = [:]
        var letters = 0
        for scalar in text.unicodeScalars {
            guard let script = script(of: scalar) else { continue }
            counts[script, default: 0] += 1
            letters += 1
        }
        guard letters > 0 else { return false }
        let share = { (scripts: [Script]) -> Double in
            Double(scripts.reduce(0) { $0 + (counts[$1] ?? 0) }) / Double(letters)
        }
        let sourceScripts = scripts(ofLanguage: source)

        switch telling {
        case .han:
            // Chinese: Han without kana or hangul (Japanese and Korean use Han too).
            // On a Japanese video Han alone is most likely Japanese (立入禁止,
            // 営業中), which a Chinese reader often cannot read: left to the
            // selection step.
            if let sourceScripts, sourceScripts.contains(.kana) { return false }
            return counts[.kana] == nil && counts[.hangul] == nil && share([.han]) >= constants.targetScriptShare
        case .kana:
            // Japanese: kana settles it. Han alone could be Chinese, which a
            // Japanese reader does not read, unless the video is not Chinese.
            if counts[.kana] != nil { return share([.kana, .han]) >= constants.targetScriptShare }
            return sourceScripts != nil && sourceScripts != [.han] && counts[.hangul] == nil
                && share([.han]) >= constants.targetScriptShare
        case .hangul, .hebrew, .greek, .thai, .devanagari:
            return share([telling]) >= constants.targetScriptShare
        case .latin, .cyrillic, .arabic:
            // Shared by many languages: French on screen is not English.
            guard let sourceScripts, !sourceScripts.contains(telling) else { return false }
            return share([telling]) >= constants.targetScriptShare
        }
    }
}
