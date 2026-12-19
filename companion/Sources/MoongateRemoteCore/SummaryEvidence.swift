import Foundation

extension RemoteSummary {
    /// Ordered input index plus both exact cue times. The index is meaningful
    /// only for the pinned subtitle revision, not a global identifier.
    public struct CueReference: Codable, Equatable, Sendable {
        public let index: Int
        public let start: Double
        public let end: Double

        public init?(index: Int, cues: [RemoteCue]) {
            guard cues.indices.contains(index) else { return nil }
            let cue = cues[index]
            guard cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.end >= cue.start,
                  cue.end < Double(Int64.max) / 1_000 else { return nil }
            self.index = index
            start = cue.start
            end = cue.end
        }
    }

    public struct EvidenceContext: Sendable {
        fileprivate let cues: [RemoteCue]
        fileprivate let revision: String

        /// No timestamp lookup, nearest match, floating-point tolerance, or
        /// remapping by text. Equal initial timestamps remain separate cues.
        public func verified(_ candidate: CueReference?, reportedStart: Double? = nil) -> CueReference? {
            guard let candidate,
                  let actual = CueReference(index: candidate.index, cues: cues),
                  actual == candidate, reportedStart.map({ $0 == actual.start }) ?? true else { return nil }
            return actual
        }
    }

    /// The caller must supply the live or already-verified current selected
    /// subtitle track. A legacy note remains readable without evidence.
    public func evidence(in track: RemoteSubtitles?) -> EvidenceContext? {
        guard let track, let sourceRevision, track.cues.count == cueCount,
              (try? track.summaryRevision()) == sourceRevision else { return nil }
        return .init(cues: track.cues, revision: sourceRevision)
    }

    /// A regular chapter/paragraph action. Unlinked legacy navigation is
    /// distinct from a cited action that can only use the same subtitle edition.
    public struct ReadingJump: Equatable, Sendable {
        private struct Citation: Equatable, Sendable {
            let cue: CueReference
            let revision: String
            let cueCount: Int
        }

        private let seconds: Double
        private let citation: Citation?

        public static func resolve(
            _ seconds: Double, citing cue: CueReference?, evidence: EvidenceContext?
        ) -> Self? {
            guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return nil }
            guard let cue else { return .init(seconds: seconds, citation: nil) }
            guard let evidence, cue.end > cue.start,
                  evidence.verified(cue, reportedStart: seconds) == cue else { return nil }
            return .init(seconds: seconds, citation: .init(cue: cue, revision: evidence.revision,
                                                          cueCount: evidence.cues.count))
        }

        /// Unlinked legacy navigation cannot be obtained from a cited action.
        public var unlinkedDestination: Double? { citation == nil ? seconds : nil }

        /// Recheck the selected packet at each handoff, including after sheet
        /// dismissal. A matching clock alone is not an edition match; the
        /// caller must still validate the mounted player and its seek bounds.
        public func verifiedCitation(in selectedTrack: RemoteSubtitles?) -> CueReference? {
            guard let citation, let selectedTrack, selectedTrack.cues.count == citation.cueCount,
                  (try? selectedTrack.summaryRevision()) == citation.revision,
                  CueReference(index: citation.cue.index, cues: selectedTrack.cues) == citation.cue else { return nil }
            return citation.cue
        }
    }
}

extension RemoteSummary.Chapter {
    /// Image presence and a subtitle hint are distinct from the time an image
    /// was actually generated. Legacy and paired metadata cannot attest a frame clock.
    public enum PictureReference: Equatable, Sendable {
        case archive
        case subtitleHint(RemoteSummary.CueReference)
    }

    public func pictureReference(in evidence: RemoteSummary.EvidenceContext?) -> PictureReference? {
        guard !jpeg.isEmpty else { return nil }
        guard let hint = evidence?.verified(pictureCue) else { return .archive }
        return .subtitleHint(hint)
    }
}

/// In-memory identity of an already mounted playback route, never archived
/// or transferred. The UI must first establish that these native objects
/// are still current and that the summary's selected subtitle digest agrees.
public struct SummaryCaptionPlaybackIdentity: Equatable, Sendable {
    private let controller: ObjectIdentifier
    private let playerItem: ObjectIdentifier
    private let edition: UUID

    public init(controller: ObjectIdentifier, playerItem: ObjectIdentifier, edition: UUID) {
        self.controller = controller
        self.playerItem = playerItem
        self.edition = edition
    }

    public func destination(
        for cue: RemoteSummary.CueReference, current: Self?, track: RemoteSubtitles,
        lastSeekableTime: Double
    ) -> Double? {
        guard current == self, lastSeekableTime.isFinite, cue.end > cue.start,
              cue.start <= lastSeekableTime,
              RemoteSummary.CueReference(index: cue.index, cues: track.cues) == cue else { return nil }
        return cue.start
    }
}
