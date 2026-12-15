import Foundation

/// One lyrics record as LRCLIB returns it, keeping only what the scoring needs.
/// Decoding is lenient: a missing or null field is empty, so one odd record never
/// spoils a whole response.
public struct LyricsCandidate: Codable, Sendable, Equatable {
    public var id: Int
    public var trackName: String
    public var artistName: String
    public var albumName: String?
    /// Seconds.
    public var duration: Double?
    public var instrumental: Bool
    public var plainLyrics: String?
    public var syncedLyrics: String?

    public init(
        id: Int,
        trackName: String,
        artistName: String,
        albumName: String? = nil,
        duration: Double? = nil,
        instrumental: Bool = false,
        plainLyrics: String? = nil,
        syncedLyrics: String? = nil
    ) {
        self.id = id
        self.trackName = trackName
        self.artistName = artistName
        self.albumName = albumName
        self.duration = duration
        self.instrumental = instrumental
        self.plainLyrics = plainLyrics
        self.syncedLyrics = syncedLyrics
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, trackName, artistName, albumName, duration, instrumental, plainLyrics, syncedLyrics
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        let track = (try? c.decodeIfPresent(String.self, forKey: .trackName)) ?? nil
        let name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil
        trackName = track ?? name ?? ""
        artistName = ((try? c.decodeIfPresent(String.self, forKey: .artistName)) ?? nil) ?? ""
        albumName = (try? c.decodeIfPresent(String.self, forKey: .albumName)) ?? nil
        duration = (try? c.decodeIfPresent(Double.self, forKey: .duration)) ?? nil
        instrumental = ((try? c.decodeIfPresent(Bool.self, forKey: .instrumental)) ?? nil) ?? false
        plainLyrics = (try? c.decodeIfPresent(String.self, forKey: .plainLyrics)) ?? nil
        syncedLyrics = (try? c.decodeIfPresent(String.self, forKey: .syncedLyrics)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(trackName, forKey: .trackName)
        try c.encode(artistName, forKey: .artistName)
        try c.encodeIfPresent(albumName, forKey: .albumName)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encode(instrumental, forKey: .instrumental)
        try c.encodeIfPresent(plainLyrics, forKey: .plainLyrics)
        try c.encodeIfPresent(syncedLyrics, forKey: .syncedLyrics)
    }

    /// The lyric lines: the plain lyrics, else the synced ones without timestamps.
    /// Blank lines are dropped.
    public var lyricLines: [String] {
        let plain = plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source = plain.isEmpty ? Self.strippingTimestamps(syncedLyrics ?? "") : plain
        return source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// A JSON array of records; a record that does not decode is skipped. Nil when
    /// the data is not an array at all.
    public static func lenientList(from data: Data) -> [LyricsCandidate]? {
        struct Lossy: Decodable {
            let value: LyricsCandidate?
            init(from decoder: Decoder) throws { value = try? LyricsCandidate(from: decoder) }
        }
        return (try? JSONDecoder().decode([Lossy].self, from: data))?.compactMap(\.value)
    }

    /// `[00:17.12] line` → `line`; also strips word timestamps `<00:17.12>`.
    static func strippingTimestamps(_ synced: String) -> String {
        synced.components(separatedBy: .newlines).map { line -> String in
            var result = ""
            var depth: Character?
            for character in line {
                if depth == nil, character == "[" || character == "<" {
                    depth = character == "[" ? "]" : ">"
                    continue
                }
                if let close = depth {
                    if character == close { depth = nil }
                    continue
                }
                result.append(character)
            }
            return result.trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }
}

/// Every threshold of the lyrics reference in one place. These are starting
/// values; the out-of-repo evaluation (`moongate-cli lyrics-check`) calibrates
/// them, with "no wrong correction" as the gate.
public struct LyricsReferenceThresholds: Sendable, Equatable, Codable {
    /// Candidates that get a full alignment after the cheap trigram pre-filter.
    public var prefilterKeep = 3
    /// A cue needs this many reading units to take part.
    public var eligibleCueUnits = 4
    /// A cue matches a place in the lyrics with this similarity…
    public var hitScore = 0.75
    /// …and this much above its reversed-text baseline.
    public var hitMargin = 0.20
    /// Places kept per cue for the monotonic path.
    public var positionsPerCue = 3
    /// A path step that goes back by more than this many units is a jump back.
    public var forwardSlack = 2
    /// Cost of a jump back (a chorus repeated, an edit that reorders).
    public var backwardJumpPenalty = 0.15

    /// Share of the eligible cue units on the path.
    public var minimumCoverage = 0.40
    public var strongCoverage = 0.55
    /// Distinct lyric lines the path touches; for lyrics under 8 lines, half of them.
    public var minimumDistinctLines = 4
    public var shortLyricsLineCount = 8
    /// Jumps back allowed: max(3, 20 % of the matched cues).
    public var minimumAllowedBackwardJumps = 3
    public var backwardJumpShare = 0.20
    /// The track name must read like the song title asked for, or the content must be very strong.
    public var titleSimilarity = 0.70
    public var titleBypassCoverage = 0.60
    /// The lyrics need this many reading units.
    public var minimumLyricsUnits = 40
    /// Up to this many seconds apart, the durations count as the same version.
    public var sameVersionDurationSeconds = 3.0
    /// "参考的歌词版本可能不同" is said only when the lengths are this far apart: at
    /// least this many seconds and this share of the video. An official video's intro,
    /// outro or label card is often 5 to 30 s, and saying it there would say nothing.
    /// When the title names a version (TV size, live…), `sameVersionDurationSeconds` counts.
    public var versionMismatchSeconds = 10.0
    public var versionMismatchShare = 0.08
    /// A record this much shorter or longer than the video (share of its length) is
    /// rejected unless the content is very strong.
    public var rejectDurationShare = 0.40

    // Correcting one cue (only the strong tier).
    public var correctionCueUnits = 6
    public var correctionScore = 0.85
    public var correctionMargin = 0.25
    /// A cue between two corrected neighbours may be corrected from this score.
    public var anchoredCorrectionScore = 0.78
    /// The three cues sit next to each other in the lyrics, at most this many units apart.
    public var anchoredMaximumGap = 2
    /// The lyric text may be this much shorter or longer than the cue…
    public var correctionLengthRatio: ClosedRange<Double> = 0.8...1.25
    /// …and at most this many units longer.
    public var correctionMaximumExtraUnits = 3
    /// A correction never changes a unit inside a run of this many recognized units
    /// that the lyrics contain as heard: a phrase of about four or five syllables, so
    /// one short common word alone does not protect a cue. Calibrated on a cover
    /// whose TV version sings other words than the record (7–10 all gave the same
    /// result there).
    public var protectedLyricPhraseUnits = 10

    // Translation context.
    public var contextExtraLines = 2
    public var contextMaximumCharacters = 1200
    public var contextMaximumBytes = 4096

    public init() {}

    public static let standard = LyricsReferenceThresholds()
}

/// The lyrics of one record as one reading, with the line each unit belongs to.
struct LyricsSequence: Sendable {
    let lines: [String]
    let lineReadings: [LyricsReading]
    /// All lines' units, in order.
    let units: [UInt32]
    /// For each unit: (line, unit index within that line's reading).
    let unitLines: [Int]
    let unitOffsets: [Int]
    /// First flat unit of every line.
    let lineStarts: [Int]

    init(lines: [String], languageCode: String?, normalizer: any LyricsReadingNormalizing) {
        self.lines = lines
        var readings: [LyricsReading] = []
        var units: [UInt32] = []
        var unitLines: [Int] = []
        var unitOffsets: [Int] = []
        var lineStarts: [Int] = []
        for (index, line) in lines.enumerated() {
            let reading = normalizer.reading(of: line, languageCode: languageCode)
            readings.append(reading)
            lineStarts.append(units.count)
            units += reading.units
            unitLines += Array(repeating: index, count: reading.count)
            unitOffsets += Array(0..<reading.count)
        }
        self.lineReadings = readings
        self.units = units
        self.unitLines = unitLines
        self.unitOffsets = unitOffsets
        self.lineStarts = lineStarts
    }

    var count: Int { units.count }

    /// The lyric lines a unit range touches.
    func lineRange(start: Int, end: Int) -> ClosedRange<Int>? {
        guard start < end, start >= 0, end <= units.count else { return nil }
        return unitLines[start]...unitLines[end - 1]
    }
}

/// Where one cue sits in the lyrics.
public struct LyricsCueMatch: Sendable, Equatable, Codable {
    /// Index of the cue in the list that was aligned.
    public let cueIndex: Int
    /// Units of the lyrics, `start..<end`.
    public let start: Int
    public let end: Int
    /// 1 − edit distance / cue units.
    public let score: Double
    /// `score` minus the reversed-text baseline.
    public let margin: Double
    public let cueUnits: Int
    /// The lyric lines the place touches.
    public let firstLine: Int
    public let lastLine: Int
}

/// The path of cues through one record's lyrics, and what it says about the match.
struct LyricsPath: Sendable {
    let matches: [LyricsCueMatch]
    let eligibleUnits: Int
    let backwardJumps: Int
    /// Places of every eligible cue that cleared the hit thresholds (the path picks among them).
    let hitCueCount: Int

    var coveredUnits: Int { matches.reduce(0) { $0 + $1.cueUnits } }
    var coverage: Double { eligibleUnits == 0 ? 0 : Double(coveredUnits) / Double(eligibleUnits) }
    var distinctLines: Set<Int> {
        var lines = Set<Int>()
        for match in matches { for line in match.firstLine...match.lastLine { lines.insert(line) } }
        return lines
    }
}

/// The alignment shared by the scoring and the cue correction: semi-global edit
/// distance of each cue against the lyrics, a reversed-text baseline, and a
/// monotonic path (Viterbi) that allows a few jumps back for repeated choruses.
enum LyricsAligner {
    struct Position {
        let start: Int
        let end: Int
        let distance: Int
    }

    /// Edit distance of `cue` against its best place in `lyrics` (free start and end
    /// in the lyrics), and up to `keep` well-separated places, best first.
    static func bestPositions(cue: [UInt32], lyrics: [UInt32], keep: Int) -> [Position] {
        let m = cue.count
        let n = lyrics.count
        guard m > 0, n > 0 else { return [] }
        var previous = [Int](repeating: 0, count: n + 1)
        var previousStart = [Int](0...n)
        var current = [Int](repeating: 0, count: n + 1)
        var currentStart = [Int](repeating: 0, count: n + 1)
        cue.withUnsafeBufferPointer { cueBuffer in
            lyrics.withUnsafeBufferPointer { lyricsBuffer in
                for i in 1...m {
                    current[0] = i
                    currentStart[0] = 0
                    let cueUnit = cueBuffer[i - 1]
                    for j in 1...n {
                        let substitution = previous[j - 1] + (cueUnit == lyricsBuffer[j - 1] ? 0 : 1)
                        let deletion = previous[j] + 1
                        let insertion = current[j - 1] + 1
                        if substitution <= deletion, substitution <= insertion {
                            current[j] = substitution
                            currentStart[j] = previousStart[j - 1]
                        } else if deletion <= insertion {
                            current[j] = deletion
                            currentStart[j] = previousStart[j]
                        } else {
                            current[j] = insertion
                            currentStart[j] = currentStart[j - 1]
                        }
                    }
                    swap(&previous, &current)
                    swap(&previousStart, &currentStart)
                }
            }
        }
        // `previous` is now the last row.
        let order = (1...n).sorted { lhs, rhs in
            previous[lhs] == previous[rhs] ? lhs < rhs : previous[lhs] < previous[rhs]
        }
        var picked: [Position] = []
        let separation = max(2, m / 2)
        for end in order {
            if picked.count >= keep { break }
            let start = previousStart[end]
            guard start < end else { continue }
            if picked.contains(where: { abs($0.end - end) < separation || ($0.start < end && start < $0.end && overlap($0, start, end) * 2 > m) }) {
                continue
            }
            picked.append(Position(start: start, end: end, distance: previous[end]))
        }
        return picked
    }

    private static func overlap(_ position: Position, _ start: Int, _ end: Int) -> Int {
        max(0, min(position.end, end) - max(position.start, start))
    }

    /// The best edit distance of `cue` anywhere in `lyrics`.
    static func bestDistance(cue: [UInt32], lyrics: [UInt32]) -> Int {
        bestPositions(cue: cue, lyrics: lyrics, keep: 1).first?.distance ?? cue.count
    }

    /// Plain edit distance similarity of two whole strings (titles, artists).
    static func similarity(_ a: [UInt32], _ b: [UInt32]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var previous = [Int](0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(
                    previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1),
                    previous[j] + 1,
                    current[j - 1] + 1
                )
            }
            swap(&previous, &current)
        }
        return max(0, 1 - Double(previous[b.count]) / Double(max(a.count, b.count)))
    }

    /// Jaccard similarity of the character trigram sets.
    static func trigramJaccard(_ a: [UInt32], _ b: [UInt32]) -> Double {
        func trigrams(_ units: [UInt32]) -> Set<UInt64> {
            guard units.count >= 3 else { return [] }
            var set = Set<UInt64>()
            set.reserveCapacity(units.count)
            for index in 0...(units.count - 3) {
                let packed = (UInt64(units[index] & 0x1FFFFF) << 42)
                    | (UInt64(units[index + 1] & 0x1FFFFF) << 21)
                    | UInt64(units[index + 2] & 0x1FFFFF)
                set.insert(packed)
            }
            return set
        }
        let left = trigrams(a)
        let right = trigrams(b)
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        let shared = left.intersection(right).count
        return Double(shared) / Double(left.union(right).count)
    }

    /// The monotonic path of `cues` (their readings) through `lyrics`.
    static func path(
        cueReadings: [[UInt32]],
        lyrics: LyricsSequence,
        thresholds: LyricsReferenceThresholds
    ) -> LyricsPath {
        struct Node {
            let cue: Int
            let start: Int
            let end: Int
            let score: Double
            let margin: Double
        }
        var nodes: [Node] = []
        var eligibleUnits = 0
        var hitCues = Set<Int>()
        for (cueIndex, units) in cueReadings.enumerated() where units.count >= thresholds.eligibleCueUnits {
            eligibleUnits += units.count
            let positions = bestPositions(cue: units, lyrics: lyrics.units, keep: thresholds.positionsPerCue)
            guard let best = positions.first else { continue }
            let bestScore = 1 - Double(best.distance) / Double(units.count)
            guard bestScore >= thresholds.hitScore else { continue }
            let baseline = 1 - Double(bestDistance(cue: units.reversed(), lyrics: lyrics.units)) / Double(units.count)
            for position in positions {
                let score = 1 - Double(position.distance) / Double(units.count)
                let margin = score - baseline
                guard score >= thresholds.hitScore, margin >= thresholds.hitMargin else { continue }
                nodes.append(Node(cue: cueIndex, start: position.start, end: position.end, score: score, margin: margin))
                hitCues.insert(cueIndex)
            }
        }
        // Earlier places first within a cue, so a tie keeps the earlier one.
        nodes.sort { $0.cue == $1.cue ? $0.start < $1.start : $0.cue < $1.cue }
        var best = [Double](repeating: 0, count: nodes.count)
        var back = [Int](repeating: -1, count: nodes.count)
        for index in nodes.indices {
            let node = nodes[index]
            var value = node.score
            var from = -1
            for earlier in 0..<index where nodes[earlier].cue < node.cue {
                let jump = node.start < nodes[earlier].end - thresholds.forwardSlack
                let candidate = best[earlier] + node.score - (jump ? thresholds.backwardJumpPenalty : 0)
                if candidate > value + 1e-12 {
                    value = candidate
                    from = earlier
                }
            }
            best[index] = value
            back[index] = from
        }
        guard let last = best.indices.max(by: { best[$0] < best[$1] || (best[$0] == best[$1] && $0 > $1) }) else {
            return LyricsPath(matches: [], eligibleUnits: eligibleUnits, backwardJumps: 0, hitCueCount: hitCues.count)
        }
        var chain: [Int] = []
        var cursor = last
        while cursor >= 0 {
            chain.append(cursor)
            cursor = back[cursor]
        }
        chain.reverse()
        var matches: [LyricsCueMatch] = []
        var jumps = 0
        var previousEnd: Int?
        for index in chain {
            let node = nodes[index]
            if let previousEnd, node.start < previousEnd - thresholds.forwardSlack { jumps += 1 }
            previousEnd = node.end
            let lines = lyrics.lineRange(start: node.start, end: node.end) ?? 0...0
            matches.append(LyricsCueMatch(
                cueIndex: node.cue,
                start: node.start,
                end: node.end,
                score: node.score,
                margin: node.margin,
                cueUnits: cueReadings[node.cue].count,
                firstLine: lines.lowerBound,
                lastLine: lines.upperBound
            ))
        }
        return LyricsPath(matches: matches, eligibleUnits: eligibleUnits, backwardJumps: jumps, hitCueCount: hitCues.count)
    }
}
