import Foundation

/// Styling for one exact subtitle packet. A row, its role, and its time must
/// come from the same packet, even while another packet is replacing it.
public struct TranscriptPresentation: Sendable {
    public enum Lane: Equatable, Sendable { case unassigned, first, second }

    public let id = UUID()
    public let subtitles: RemoteSubtitles
    private let lanes: TranscriptSpeakerLanes?

    /// A stream can borrow text without proving that it plays on this track's
    /// source clock; that pathway supplies no authority for directional roles.
    public init(subtitles: RemoteSubtitles, usesTrackSpeakerRoles: Bool) {
        self.subtitles = subtitles
        lanes = usesTrackSpeakerRoles ? TranscriptSpeakerLanes(cues: subtitles.cues) : nil
    }

    public func row(at index: Int) -> (cue: RemoteCue, lane: Lane)? {
        guard subtitles.cues.indices.contains(index) else { return nil }
        let cue = subtitles.cues[index]
        return (cue, lanes?.lane(for: cue) ?? .unassigned)
    }
}

struct TranscriptSpeakerLanes: Sendable {
    let first: Int?
    let second: Int?
    private let ambiguousStarts: Set<Double>

    private static func existingVoice(_ cue: RemoteCue) -> Int? {
        guard cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.start < cue.end,
              let id = cue.voice, id >= 0 else { return nil }
        return id
    }

    init(cues: [RemoteCue]) {
        var starts: [Double: Int] = [:]
        var ambiguous = Set<Double>()
        for cue in cues {
            guard let id = Self.existingVoice(cue) else { continue }
            if let previous = starts[cue.start], previous != id { ambiguous.insert(cue.start) }
            else { starts[cue.start] = id }
        }
        var firstSeen: [Int: Double] = [:]
        for (start, id) in starts where !ambiguous.contains(start) {
            firstSeen[id] = min(start, firstSeen[id] ?? start)
        }
        // A simultaneous conflicting start cannot choose a side. After discarding
        // those ties, the first two *observed* roles never depend on input order,
        // the playhead, scrolling, numeric IDs, or currently mounted view rows.
        let voices = firstSeen.sorted { $0.value < $1.value }.map(\.key)
        first = voices.first
        second = voices.dropFirst().first
        ambiguousStarts = ambiguous
    }

    func lane(for cue: RemoteCue) -> TranscriptPresentation.Lane {
        guard let first, let second, let id = Self.existingVoice(cue),
              !ambiguousStarts.contains(cue.start) else { return .unassigned }
        if id == first { return .first }
        if id == second { return .second }
        // Do not force a third speaker, missing voice, or invalid legacy marker
        // into one of the established sides.
        return .unassigned
    }
}
