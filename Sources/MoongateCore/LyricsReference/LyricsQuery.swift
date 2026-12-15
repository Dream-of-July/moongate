import Foundation

/// What to ask LRCLIB for one video: the song title and artist guessed from the
/// video title and the channel name. Nothing else about the video (no link, id,
/// path or account) is ever part of it.
public struct LyricsQuery: Sendable, Equatable, Codable {
    /// A version the title names; the official lyrics may differ from what is sung.
    public enum VersionHint: String, Sendable, Equatable, Codable {
        case tvSize, short, live, remix, chorus, acoustic, other
    }

    /// One LRCLIB `/api/search` request.
    public struct Request: Sendable, Equatable, Hashable, Codable {
        public var trackName: String?
        public var artistName: String?
        /// Free text (`q=`), only when the structured requests found nothing.
        public var freeText: String?

        public init(trackName: String? = nil, artistName: String? = nil, freeText: String? = nil) {
            self.trackName = trackName
            self.artistName = artistName
            self.freeText = freeText
        }
    }

    /// At most two, best first.
    public var trackCandidates: [String]
    /// At most two, best first; the channel name comes last.
    public var artistCandidates: [String]
    /// The anime or film the song belongs to (『』 beside 「」); never sent.
    public var workTitle: String?
    public var isLikelyCover: Bool
    public var versionHint: VersionHint?
    /// At most three, asked one after another until a match is accepted. The free
    /// text one is asked only when the others returned nothing.
    public var requests: [Request]

    public init(
        trackCandidates: [String],
        artistCandidates: [String],
        workTitle: String? = nil,
        isLikelyCover: Bool = false,
        versionHint: VersionHint? = nil,
        requests: [Request]
    ) {
        self.trackCandidates = trackCandidates
        self.artistCandidates = artistCandidates
        self.workTitle = workTitle
        self.isLikelyCover = isLikelyCover
        self.versionHint = versionHint
        self.requests = requests
    }

    /// The free-text request, if the plan has one.
    public var freeTextRequest: Request? { requests.first { $0.freeText != nil } }
}

/// Builds the `LyricsQuery` of a video from its title and channel name. Pure and
/// deterministic, so it is tested on titles alone.
public enum LyricsQueryBuilder {
    /// nil when no song title can be told apart from the video title.
    public static func build(title: String, uploader: String?) -> LyricsQuery? {
        var text = title.replacingOccurrences(of: "／", with: " / ")
        text = collapsedWhitespace(text.precomposedStringWithCompatibilityMapping)
        guard !text.isEmpty else { return nil }

        let lowered = text.lowercased()
        let isLikelyCover = coverMarkers.contains { lowered.contains($0) }

        // Segments: "A | B", "A / B". The one with the song title is the subject; the
        // others name artists.
        let segments = splitSegments(text)
        var titleArtists: [String] = []
        var rawTracks: [String] = []
        var workTitle: String?
        var isDashPair = false

        let corner = innermostBracketed(in: text, open: "「", close: "」")
        let whiteCorner = innermostBracketed(in: text, open: "『", close: "』")
        let subjectSegmentIndex: Int
        if let corner {
            rawTracks.append(corner)
            if let whiteCorner, whiteCorner != corner { workTitle = whiteCorner }
            subjectSegmentIndex = segments.firstIndex { $0.contains("「") } ?? 0
        } else if let whiteCorner {
            rawTracks.append(whiteCorner)
            subjectSegmentIndex = segments.firstIndex { $0.contains("『") } ?? 0
        } else {
            subjectSegmentIndex = 0
            let cleaned = strippingVideoWords(strippingBracketGroups(segments.first ?? text))
            if let (left, right) = dashSplit(cleaned) {
                // "Artist - Song" is the usual order; the other one is tried too.
                rawTracks += [right, left]
                titleArtists += [left, right]
                isDashPair = true
            } else {
                rawTracks.append(cleaned)
            }
        }
        for (index, segment) in segments.enumerated() where index != subjectSegmentIndex {
            let name = strippingVideoWords(strippingBracketGroups(segment))
            if !name.isEmpty { titleArtists.append(name) }
        }

        // Version modifiers and featured artists come off the song title.
        var versionHint: LyricsQuery.VersionHint?
        var tracks: [String] = []
        var featured: [String] = []
        for track in rawTracks {
            let stripped = strippingVersionModifiers(track)
            if versionHint == nil { versionHint = stripped.hint }
            let featuring = splittingFeaturing(stripped.text)
            featured += featuring.artists
            let value = trimmedPunctuation(strippingVideoWords(featuring.track))
            if hasVisibleCharacters(value), !tracks.contains(value) { tracks.append(value) }
        }
        if versionHint == nil { versionHint = versionHintIn(lowered) }
        guard let primaryTrack = tracks.first else { return nil }
        if isDashPair, tracks.count == 2 {
            // "Artist - Song feat. B": the swapped request pairs the two sides as they
            // were cleaned (no "feat. B"), so the sides keep their own names and B
            // comes only after both.
            titleArtists.replaceSubrange(0..<2, with: [tracks[1], tracks[0]])
        }
        titleArtists += featured

        // The channel name is a guess at the artist, last, and never for a cover:
        // a cover's channel is the singer, not the artist.
        var candidates = titleArtists.map { trimmedPunctuation(strippingVideoWords($0)) }
        if !isLikelyCover, let uploader {
            candidates.append(cleanedChannelName(uploader))
        }
        var artists: [String] = []
        for artist in candidates where hasVisibleCharacters(artist) && !artists.contains(artist) {
            // The song title is not its own artist, except in the swapped "A - B" order.
            if !isDashPair, artist == primaryTrack { continue }
            artists.append(artist)
        }
        let trackPair = Array(tracks.prefix(2))
        artists = Array(artists.prefix(2))

        var requests: [LyricsQuery.Request] = []
        if isDashPair, trackPair.count == 2, artists.count == 2 {
            requests.append(.init(trackName: trackPair[0], artistName: artists[0]))
            requests.append(.init(trackName: trackPair[1], artistName: artists[1]))
            requests.append(.init(freeText: "\(artists[0]) \(trackPair[0])"))
        } else {
            if let artist = artists.first, !isLikelyCover {
                requests.append(.init(trackName: primaryTrack, artistName: artist))
            }
            requests.append(.init(trackName: primaryTrack))
            let free = [primaryTrack, isLikelyCover ? nil : artists.first].compactMap { $0 }.joined(separator: " ")
            requests.append(.init(freeText: free))
        }
        return LyricsQuery(
            trackCandidates: trackPair,
            artistCandidates: artists,
            workTitle: workTitle,
            isLikelyCover: isLikelyCover,
            versionHint: versionHint,
            requests: Array(requests.prefix(3))
        )
    }

    // MARK: - Pieces

    static let coverMarkers = ["歌ってみた", "cover", "カバー", "弾いてみた", "翻唱", "커버"]

    /// Words that say what kind of video it is, not what the song is called.
    static let videoWords: [String] = [
        "official music video", "official lyric video", "official video", "official audio",
        "music video", "lyric video", "lyrics video", "music clip",
        "ミュージックビデオ", "ミュージッククリップ", "音乐录影带", "音樂錄影帶", "뮤직비디오",
        "official", "公式", "audio", "full", "4k", "hd", "mv", "pv",
    ] + MusicTitleMarkers.markers

    static func collapsedWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func splitSegments(_ text: String) -> [String] {
        var parts: [String] = [text]
        for separator in ["|", " / "] {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        return parts.map { collapsedWhitespace($0) }.filter { !$0.isEmpty }
    }

    /// The innermost `open…close` text, or nil.
    static func innermostBracketed(in text: String, open: Character, close: Character) -> String? {
        var stack: [String.Index] = []
        var best: String?
        var bestDepth = -1
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == open {
                stack.append(text.index(after: index))
            } else if character == close, let start = stack.popLast() {
                let depth = stack.count
                let inner = collapsedWhitespace(String(text[start..<index]))
                if !inner.isEmpty, depth > bestDepth || (depth == bestDepth && best == nil) {
                    best = inner
                    bestDepth = depth
                }
            }
            index = text.index(after: index)
        }
        return best
    }

    /// Removes 【…】, […] and (…) groups that only describe the video
    /// (all of them when the title has no CJK brackets).
    static func strippingBracketGroups(_ text: String) -> String {
        var result = text
        for (open, close) in [("【", "】"), ("[", "]"), ("(", ")"), ("〔", "〕")] {
            while let lower = result.range(of: open),
                  let upper = result.range(of: close, range: lower.upperBound..<result.endIndex) {
                let inner = result[lower.upperBound..<upper.lowerBound].lowercased()
                // A bracket naming a featured artist stays for `splittingFeaturing`.
                if open == "(", ["feat.", "ft.", "featuring"].contains(where: inner.contains) {
                    let featuring = String(result[lower.upperBound..<upper.lowerBound])
                    result.replaceSubrange(lower.lowerBound..<upper.upperBound, with: " " + featuring + " ")
                    continue
                }
                result.replaceSubrange(lower.lowerBound..<upper.upperBound, with: " ")
            }
        }
        return collapsedWhitespace(result)
    }

    /// Removes the video-type words as whole words.
    static func strippingVideoWords(_ text: String) -> String {
        var result = text
        for word in videoWords {
            result = removingWord(word, from: result)
        }
        return collapsedWhitespace(result)
    }

    private static func removingWord(_ word: String, from text: String) -> String {
        var result = text
        var searchStart = result.startIndex
        while let range = result.range(of: word, options: [.caseInsensitive], range: searchStart..<result.endIndex) {
            // Only a word that starts (ends) with a letter needs a boundary there.
            let beforeOK = range.lowerBound == result.startIndex
                || !(word.first.map(isASCIIAlphanumeric) ?? false)
                || !isASCIIAlphanumeric(result[result.index(before: range.lowerBound)])
            let afterOK = range.upperBound == result.endIndex
                || !(word.last.map(isASCIIAlphanumeric) ?? false)
                || !isASCIIAlphanumeric(result[range.upperBound])
            // CJK words have no word boundary to check.
            let isCJKWord = word.unicodeScalars.contains { $0.value > 0x2E80 }
            if beforeOK && afterOK || isCJKWord {
                result.replaceSubrange(range, with: " ")
                searchStart = result.startIndex
            } else {
                searchStart = range.upperBound
            }
        }
        return result
    }

    private static func isASCIIAlphanumeric(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return false }
        return (0x30...0x39).contains(scalar.value) || (0x41...0x5A).contains(scalar.value)
            || (0x61...0x7A).contains(scalar.value)
    }

    /// "A - B" (spaced dash) into its two sides.
    static func dashSplit(_ text: String) -> (String, String)? {
        for separator in [" - ", " – ", " — "] {
            if let range = text.range(of: separator) {
                let left = collapsedWhitespace(String(text[..<range.lowerBound]))
                let right = collapsedWhitespace(String(text[range.upperBound...]))
                if hasVisibleCharacters(left), hasVisibleCharacters(right) { return (left, right) }
            }
        }
        return nil
    }

    /// Takes 〜…〜 / ~…~ and version brackets off a song title.
    static func strippingVersionModifiers(_ text: String) -> (text: String, hint: LyricsQuery.VersionHint?) {
        var result = text
        var hint: LyricsQuery.VersionHint?
        for (open, close) in [("〜", "〜"), ("~", "~")] {
            while let lower = result.range(of: open),
                  let upper = result.range(of: close, range: lower.upperBound..<result.endIndex) {
                let inner = String(result[lower.upperBound..<upper.lowerBound])
                hint = hint ?? versionHintIn(inner.lowercased()) ?? .other
                result.replaceSubrange(lower.lowerBound..<upper.upperBound, with: " ")
            }
        }
        for (open, close) in [("(", ")"), ("[", "]"), ("【", "】")] {
            var searchStart = result.startIndex
            while let lower = result.range(of: open, range: searchStart..<result.endIndex),
                  let upper = result.range(of: close, range: lower.upperBound..<result.endIndex) {
                let inner = result[lower.upperBound..<upper.lowerBound].lowercased()
                if let found = versionHintIn(inner) {
                    hint = hint ?? found
                    result.replaceSubrange(lower.lowerBound..<upper.upperBound, with: " ")
                    searchStart = result.startIndex
                } else {
                    searchStart = upper.upperBound
                }
            }
        }
        // A trailing modifier without brackets: "Song TV size", "Song (Live)" handled above.
        let lowered = result.lowercased()
        for marker in ["tv size", "tv ver", "short ver"] {
            if let range = lowered.range(of: marker) {
                let offset = lowered.distance(from: lowered.startIndex, to: range.lowerBound)
                result = String(result.prefix(offset))
                hint = hint ?? versionHintIn(marker)
                break
            }
        }
        return (collapsedWhitespace(result), hint)
    }

    static func versionHintIn(_ lowered: String) -> LyricsQuery.VersionHint? {
        if lowered.contains("tv size") || lowered.contains("tvsize") || lowered.contains("tv ver") { return .tvSize }
        if lowered.contains("short") || lowered.contains("ショート") { return .short }
        if lowered.contains("live") || lowered.contains("ライブ") { return .live }
        if lowered.contains("remix") || lowered.contains("リミックス") { return .remix }
        if lowered.contains("合唱") || lowered.contains("chorus") { return .chorus }
        if lowered.contains("acoustic") || lowered.contains("アコースティック") { return .acoustic }
        if lowered.contains("ver.") || lowered.contains("version") || lowered.contains("ver ") || lowered.hasSuffix("ver") {
            return .other
        }
        return nil
    }

    /// "Song feat. B" → ("Song", ["B"]).
    static func splittingFeaturing(_ text: String) -> (track: String, artists: [String]) {
        let lowered = text.lowercased()
        for marker in [" feat. ", " ft. ", " featuring ", " feat ", " ft "] {
            if let range = lowered.range(of: marker) {
                let offset = lowered.distance(from: lowered.startIndex, to: range.lowerBound)
                let markerLength = lowered.distance(from: range.lowerBound, to: range.upperBound)
                let track = String(text.prefix(offset))
                let rest = String(text.dropFirst(offset + markerLength))
                let names = rest.components(separatedBy: CharacterSet(charactersIn: ",&、"))
                    .map { trimmedPunctuation(collapsedWhitespace($0)) }
                    .filter(hasVisibleCharacters)
                return (collapsedWhitespace(track), names)
            }
        }
        return (text, [])
    }

    /// The channel name without " - Topic", VEVO, "Official", チャンネル and the like.
    static func cleanedChannelName(_ uploader: String) -> String {
        var value = collapsedWhitespace(uploader.precomposedStringWithCompatibilityMapping)
        for suffix in [" - topic", "vevo", "official channel", "official", "公式チャンネル", "公式", "チャンネル",
                       "channel", "オフィシャル"] {
            value = removingWord(suffix, from: value)
        }
        return trimmedPunctuation(collapsedWhitespace(value))
    }

    static func trimmedPunctuation(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "-–—|/・:：,，、\"'“”‘’()（）[]【】「」『』〜~")))
    }

    static func hasVisibleCharacters(_ text: String) -> Bool {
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
}
