import Foundation

/// How sure the scoring is that a record is the song of the video.
public enum LyricsReferenceTier: String, Sendable, Equatable, Codable {
    /// Lines may be corrected and the lyrics go to the translator.
    case strong
    /// Nothing is used; kept for `lyrics-check` and the evaluation only.
    case weak
}

/// Why a record was not taken.
public enum LyricsCandidateRejection: String, Sendable, Equatable, Codable {
    case instrumental
    case noLyrics
    case duplicate
    case prefiltered
    case tooShort
    case lowCoverage
    case fewLines
    case tooManyJumps
    case titleMismatch
    case durationMismatch
}

/// The numbers behind one record's verdict.
public struct LyricsCandidateEvaluation: Sendable, Equatable, Codable {
    public let candidateID: Int
    public let trackName: String
    public let artistName: String
    public var trigramSimilarity: Double = 0
    public var lyricsUnits: Int = 0
    public var lyricLineCount: Int = 0
    public var coverage: Double = 0
    public var matchedCueCount: Int = 0
    public var distinctLineCount: Int = 0
    public var backwardJumps: Int = 0
    public var titleSimilarity: Double = 0
    public var artistSimilarity: Double = 0
    public var durationDifferenceSeconds: Double?
    public var versionMismatch = false
    public var rankScore: Double = 0
    public var tier: LyricsReferenceTier?
    public var rejection: LyricsCandidateRejection?

    public var isAccepted: Bool { tier != nil }
}

/// A record the scoring accepted, with what the translator and the cue correction
/// need from it. Only the strong tier is ever used.
public struct AcceptedLyricsReference: Sendable, Equatable {
    public let provider: String
    public let candidate: LyricsCandidate
    public let lines: [String]
    public let languageCode: String?
    public let tier: LyricsReferenceTier
    public let coverage: Double
    public let matchedCueCount: Int
    public let versionMismatch: Bool
    public let mediaDurationSeconds: Double?
    public let algorithmVersion: Int

    public init(
        provider: String = "lrclib",
        candidate: LyricsCandidate,
        lines: [String],
        languageCode: String?,
        tier: LyricsReferenceTier,
        coverage: Double,
        matchedCueCount: Int,
        versionMismatch: Bool,
        mediaDurationSeconds: Double?,
        algorithmVersion: Int
    ) {
        self.provider = provider
        self.candidate = candidate
        self.lines = lines
        self.languageCode = languageCode
        self.tier = tier
        self.coverage = coverage
        self.matchedCueCount = matchedCueCount
        self.versionMismatch = versionMismatch
        self.mediaDurationSeconds = mediaDurationSeconds
        self.algorithmVersion = algorithmVersion
    }

    /// `"lrclib:<id>"`: where the reference came from, for the library record.
    public var sourceValue: String { "\(provider):\(candidate.id)" }
}

/// Every record's evaluation and the one taken, if any.
public struct LyricsScoringReport: Sendable, Equatable {
    public let evaluations: [LyricsCandidateEvaluation]
    /// The best accepted record (strong or weak); nil when none was accepted.
    public let best: AcceptedLyricsReference?
}

/// Decides whether a record's lyrics are the song of the video by aligning the
/// recognized cues to the lyrics in reading space.
public struct LyricsCandidateScorer: Sendable {
    /// Bumped with any change of the scoring or the alignment rules.
    public static let algorithmVersion = 2

    public let normalizer: any LyricsReadingNormalizing
    public let thresholds: LyricsReferenceThresholds

    public init(normalizer: any LyricsReadingNormalizing, thresholds: LyricsReferenceThresholds = .standard) {
        self.normalizer = normalizer
        self.thresholds = thresholds
    }

    public var algorithmVersion: Int { Self.algorithmVersion * 100 + normalizer.algorithmVersion }

    /// - Parameters:
    ///   - cueTexts: the recognized subtitle's lines, in order.
    ///   - mediaDurationSeconds: the video's length, when known.
    public func evaluate(
        cueTexts: [String],
        candidates: [LyricsCandidate],
        query: LyricsQuery,
        languageCode: String?,
        mediaDurationSeconds: Double?
    ) -> LyricsScoringReport {
        let cueReadings = cueTexts.map { normalizer.reading(of: $0, languageCode: languageCode).units }
        let allCueUnits = cueReadings.flatMap { $0 }
        var evaluations: [LyricsCandidateEvaluation] = []
        var seen = Set<Int>()
        var usable: [(index: Int, candidate: LyricsCandidate, lines: [String], sequence: LyricsSequence)] = []

        for candidate in candidates {
            var evaluation = LyricsCandidateEvaluation(
                candidateID: candidate.id, trackName: candidate.trackName, artistName: candidate.artistName
            )
            guard seen.insert(candidate.id).inserted else {
                evaluation.rejection = .duplicate
                evaluations.append(evaluation)
                continue
            }
            if candidate.instrumental {
                evaluation.rejection = .instrumental
                evaluations.append(evaluation)
                continue
            }
            let lines = candidate.lyricLines
            guard !lines.isEmpty else {
                evaluation.rejection = .noLyrics
                evaluations.append(evaluation)
                continue
            }
            let sequence = LyricsSequence(lines: lines, languageCode: languageCode, normalizer: normalizer)
            evaluation.lyricsUnits = sequence.count
            evaluation.lyricLineCount = lines.count
            evaluation.trigramSimilarity = LyricsAligner.trigramJaccard(allCueUnits, sequence.units)
            guard sequence.count >= thresholds.minimumLyricsUnits else {
                evaluation.rejection = .tooShort
                evaluations.append(evaluation)
                continue
            }
            evaluations.append(evaluation)
            usable.append((evaluations.count - 1, candidate, lines, sequence))
        }

        // Only the closest few get a full alignment.
        let ranked = usable.sorted { lhs, rhs in
            let left = evaluations[lhs.index].trigramSimilarity
            let right = evaluations[rhs.index].trigramSimilarity
            return left == right ? lhs.index < rhs.index : left > right
        }
        let aligned = ranked.prefix(thresholds.prefilterKeep)
        for entry in ranked.dropFirst(thresholds.prefilterKeep) {
            evaluations[entry.index].rejection = .prefiltered
        }

        let trackReadings = query.trackCandidates.map { normalizer.reading(of: $0, languageCode: languageCode).units }
        let artistReadings = query.artistCandidates.map { normalizer.reading(of: $0, languageCode: languageCode).units }
        var bestIndex: Int?
        var bestEntry: (candidate: LyricsCandidate, lines: [String])?
        for entry in aligned {
            var evaluation = evaluations[entry.index]
            let path = LyricsAligner.path(cueReadings: cueReadings, lyrics: entry.sequence, thresholds: thresholds)
            evaluation.coverage = path.coverage
            evaluation.matchedCueCount = path.matches.count
            evaluation.distinctLineCount = path.distinctLines.count
            evaluation.backwardJumps = path.backwardJumps
            let candidateTitle = normalizer.reading(of: entry.candidate.trackName, languageCode: languageCode).units
            let candidateArtist = normalizer.reading(of: entry.candidate.artistName, languageCode: languageCode).units
            evaluation.titleSimilarity = trackReadings.map { LyricsAligner.similarity($0, candidateTitle) }.max() ?? 0
            evaluation.artistSimilarity = artistReadings.map { LyricsAligner.similarity($0, candidateArtist) }.max() ?? 0
            var durationScore = 0.5
            if let media = mediaDurationSeconds, media > 0, let duration = entry.candidate.duration, duration > 0 {
                let difference = abs(duration - media)
                evaluation.durationDifferenceSeconds = difference
                evaluation.versionMismatch = Self.isVersionMismatch(
                    difference: difference, mediaDurationSeconds: media,
                    titleNamesVersion: query.versionHint != nil, thresholds: thresholds
                )
                durationScore = difference <= thresholds.sameVersionDurationSeconds ? 1 : max(0, 1 - difference / media)
            }
            evaluation.rankScore = 0.6 * evaluation.coverage + 0.2 * evaluation.titleSimilarity
                + 0.1 * evaluation.artistSimilarity + 0.1 * durationScore
            evaluation.rejection = rejection(of: evaluation, mediaDurationSeconds: mediaDurationSeconds)
            if evaluation.rejection == nil {
                evaluation.tier = evaluation.coverage >= thresholds.strongCoverage ? .strong : .weak
                let current = bestIndex.map { evaluations[$0] }
                if current == nil || Self.ranksAbove(evaluation, current!) {
                    bestIndex = entry.index
                    bestEntry = (entry.candidate, entry.lines)
                }
            }
            evaluations[entry.index] = evaluation
        }

        let best: AcceptedLyricsReference? = bestIndex.flatMap { index in
            guard let entry = bestEntry, let tier = evaluations[index].tier else { return nil }
            return AcceptedLyricsReference(
                candidate: entry.candidate,
                lines: entry.lines,
                languageCode: languageCode,
                tier: tier,
                coverage: evaluations[index].coverage,
                matchedCueCount: evaluations[index].matchedCueCount,
                versionMismatch: evaluations[index].versionMismatch,
                mediaDurationSeconds: mediaDurationSeconds,
                algorithmVersion: algorithmVersion
            )
        }
        return LyricsScoringReport(evaluations: evaluations, best: best)
    }

    /// Whether the lengths differ enough to tell the person the version may differ.
    static func isVersionMismatch(
        difference: Double, mediaDurationSeconds: Double, titleNamesVersion: Bool,
        thresholds: LyricsReferenceThresholds
    ) -> Bool {
        if titleNamesVersion { return difference > thresholds.sameVersionDurationSeconds }
        return difference > max(thresholds.versionMismatchSeconds, thresholds.versionMismatchShare * mediaDurationSeconds)
    }

    /// Strong before weak, then the rank score, then the earlier record.
    static func ranksAbove(_ lhs: LyricsCandidateEvaluation, _ rhs: LyricsCandidateEvaluation) -> Bool {
        let leftStrong = lhs.tier == .strong
        let rightStrong = rhs.tier == .strong
        if leftStrong != rightStrong { return leftStrong }
        return lhs.rankScore > rhs.rankScore + 1e-12
    }

    private func rejection(
        of evaluation: LyricsCandidateEvaluation,
        mediaDurationSeconds: Double?
    ) -> LyricsCandidateRejection? {
        guard evaluation.coverage >= thresholds.minimumCoverage else { return .lowCoverage }
        let neededLines = evaluation.lyricLineCount < thresholds.shortLyricsLineCount
            ? Int((Double(evaluation.lyricLineCount) * 0.5).rounded(.up))
            : thresholds.minimumDistinctLines
        guard evaluation.distinctLineCount >= neededLines else { return .fewLines }
        let allowedJumps = max(
            thresholds.minimumAllowedBackwardJumps,
            Int(Double(evaluation.matchedCueCount) * thresholds.backwardJumpShare)
        )
        guard evaluation.backwardJumps <= allowedJumps else { return .tooManyJumps }
        guard evaluation.titleSimilarity >= thresholds.titleSimilarity
            || evaluation.coverage >= thresholds.titleBypassCoverage else { return .titleMismatch }
        if let media = mediaDurationSeconds, media > 0, let difference = evaluation.durationDifferenceSeconds,
           difference > thresholds.rejectDurationShare * media,
           evaluation.coverage < thresholds.titleBypassCoverage {
            return .durationMismatch
        }
        return nil
    }
}
