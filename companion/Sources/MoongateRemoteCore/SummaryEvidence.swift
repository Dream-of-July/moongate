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
        return .init(cues: track.cues)
    }
}
