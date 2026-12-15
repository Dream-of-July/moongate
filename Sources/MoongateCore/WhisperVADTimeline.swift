import Foundation

/// whisper.cpp `--vad` decodes a shortened clock: the speech segments Silero found, back to back,
/// each but the last carrying `overlapSeconds` of the audio that follows it, with
/// `silenceSeconds` of inserted silence between them. whisper.cpp (checked on 1.8.6) maps SEGMENT
/// timestamps back to the original clock through a table, but leaves token `offsets` and `t_dtw`
/// on the shortened clock. Words built from tokens therefore drift earlier by the total silence
/// removed so far (seconds after a few minutes, minutes in a long talk).
///
/// This rebuilds whisper.cpp's table (`whisper_vad` + `map_processed_to_original_time` in
/// src/whisper.cpp) from the speech segments whisper-cli logs to stderr, so token times can be put
/// back on the video's clock before any other timing rule runs. Pure and deterministic.
/// Mirrored in windows/MoongateCore/Asr.cs `WhisperVadTimeline`.
public struct WhisperVADTimeline: Equatable, Sendable {
    public struct SpeechSegment: Equatable, Sendable {
        public let startSeconds: Double
        public let endSeconds: Double
        public init(startSeconds: Double, endSeconds: Double) {
            self.startSeconds = startSeconds
            self.endSeconds = endSeconds
        }
    }

    /// One kept speech segment: where it sits on the shortened clock and on the original clock.
    public struct Chunk: Equatable, Sendable {
        public let processedStart: Double
        public let processedEnd: Double
        public let originalStart: Double
        public let originalEnd: Double
    }

    public enum Edge: Sendable { case start, end }

    /// whisper.cpp defaults (`--vad-samples-overlap 0.10`, the 0.1 s of zeros it inserts).
    /// Single source of truth: Tests/fixtures/whisper-timing-constants.json `vadClock`.
    public static let defaultOverlapSeconds = 0.10
    public static let insertedSilenceSeconds = 0.10

    public let chunks: [Chunk]

    public init(
        speechSegments: [SpeechSegment],
        overlapSeconds: Double = WhisperVADTimeline.defaultOverlapSeconds,
        silenceSeconds: Double = WhisperVADTimeline.insertedSilenceSeconds,
        audioDurationSeconds: Double? = nil
    ) {
        // whisper.cpp works in samples (16 kHz) and centiseconds; doing the same keeps the table
        // identical to the one it used for the segment timestamps.
        let sampleRate = 16_000
        let overlapSamples = Int(overlapSeconds * Double(sampleRate))
        let silenceSamples = Int(silenceSeconds * Double(sampleRate))
        let totalSamples = audioDurationSeconds.map { Int($0 * Double(sampleRate)) }
        func csToSamples(_ cs: Int) -> Int { Int(Double(cs) / 100.0 * Double(sampleRate)) }
        func samplesToCS(_ samples: Int) -> Int { samples * 100 / sampleRate }

        let ordered = speechSegments
            .filter { $0.endSeconds > $0.startSeconds }
            .sorted { $0.startSeconds < $1.startSeconds }
        var chunks: [Chunk] = []
        var offset = 0
        for (index, segment) in ordered.enumerated() {
            let startCS = Int((segment.startSeconds * 100).rounded())
            let endCS = Int((segment.endSeconds * 100).rounded())
            var startSample = csToSamples(startCS)
            var endSample = csToSamples(endCS)
            if index < ordered.count - 1 { endSample += overlapSamples }
            if let totalSamples {
                startSample = min(startSample, max(0, totalSamples - 1))
                endSample = min(endSample, totalSamples)
            }
            let length = endSample - startSample
            guard length > 0 else { continue }
            chunks.append(Chunk(
                processedStart: Double(samplesToCS(offset)) / 100,
                processedEnd: Double(samplesToCS(offset + length)) / 100,
                originalStart: Double(startCS) / 100,
                originalEnd: Double(endCS) / 100
            ))
            offset += length
            if index < ordered.count - 1 { offset += silenceSamples }
        }
        self.chunks = chunks
    }

    public var isEmpty: Bool { chunks.isEmpty }

    /// Silence whisper never heard, in seconds (the drift a word at the end of the file shows).
    public var removedSeconds: Double {
        guard let last = chunks.last else { return 0 }
        return last.originalEnd - last.processedEnd
    }

    /// Maps a shortened-clock time to the original clock. Inside a chunk the chunk's whole span
    /// (speech plus its overlap tail) is scaled onto the speech span. That is NOT exactly what
    /// whisper.cpp does: its segment times are a plain shift (`originalStart + (value -
    /// processedStart)`, the overlap tail landing after the speech end), checked on 1.8.6 against
    /// a 48-minute talk (segment ends equal the shifted last-token ends; the scaled map is up to
    /// 0.10 s early near a chunk's end). The scaled map is kept on purpose: every timing constant
    /// and profile decision since was measured on it, and the plain shift measured worse against
    /// human captions on the timing regression samples (ends 0.05–0.10 s later, one TED talk read as
    /// lyrics). Switching means re-tuning the speech onset / hold and the detector together.
    /// In the inserted silence between two chunks whisper.cpp interpolates across the whole removed
    /// gap; a word edge there is snapped instead (a start to the next chunk's start, an end to the
    /// previous chunk's end), so a word never stretches over silence it did not hear.
    public func originalSeconds(processed value: Double, edge: Edge) -> Double {
        guard let first = chunks.first, let last = chunks.last else { return value }
        if value <= first.processedStart { return first.originalStart - (first.processedStart - value) }
        if value >= last.processedEnd { return last.originalEnd + (value - last.processedEnd) }
        // Last chunk whose processedStart <= value.
        var lo = 0
        var hi = chunks.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if chunks[mid].processedStart <= value { lo = mid } else { hi = mid - 1 }
        }
        let chunk = chunks[lo]
        if value <= chunk.processedEnd {
            let span = chunk.processedEnd - chunk.processedStart
            guard span > 0 else { return chunk.originalStart }
            let fraction = (value - chunk.processedStart) / span
            return chunk.originalStart + fraction * (chunk.originalEnd - chunk.originalStart)
        }
        // Between chunk `lo` and `lo + 1` (lo < last, because value < last.processedEnd).
        switch edge {
        case .start: return chunks[lo + 1].originalStart
        case .end: return chunk.originalEnd
        }
    }

    /// The end of a span (a token, a cue) that starts at `start`, on the original clock. An end
    /// past the chunk that holds the start is snapped to that chunk's speech end, as an end in the
    /// inserted silence is: whisper's token end often equals the next token's start, inside the
    /// next chunk, and scaling it there would stretch the word across the whole removed pause.
    public func originalSeconds(processedEnd end: Double, spanStart start: Double) -> Double {
        let mapped = originalSeconds(processed: end, edge: .end)
        guard let index = chunkIndex(processedStart: start), index < chunks.count - 1,
              end > chunks[index].processedEnd else { return mapped }
        return min(mapped, chunks[index].originalEnd)
    }

    /// The chunk a span starting at `value` belongs to, as `originalSeconds(edge: .start)` maps it:
    /// a start in the inserted silence belongs to the next chunk. nil without chunks.
    public func chunkIndex(processedStart value: Double) -> Int? {
        guard !chunks.isEmpty else { return nil }
        var lo = 0
        var hi = chunks.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if chunks[mid].processedStart <= value { lo = mid } else { hi = mid - 1 }
        }
        if value > chunks[lo].processedEnd { return min(lo + 1, chunks.count - 1) }
        return lo
    }

    /// whisper-cli (`--vad`, any print level except `-np`) logs one line per speech segment:
    /// `whisper_vad_segments_from_probs: VAD segment 3: start = 12.34, end = 15.60 (duration: 3.26)`.
    /// Seconds. Lines that do not match are ignored.
    public static func speechSegments(fromLog lines: [String]) -> [SpeechSegment] {
        var result: [SpeechSegment] = []
        for line in lines {
            guard let marker = line.range(of: "VAD segment ") else { continue }
            let rest = line[marker.upperBound...]
            guard let startRange = rest.range(of: "start = "),
                  let endRange = rest.range(of: "end = ") else { continue }
            let startText = rest[startRange.upperBound...].prefix { $0.isNumber || $0 == "." }
            let endText = rest[endRange.upperBound...].prefix { $0.isNumber || $0 == "." }
            guard let start = Double(startText), let end = Double(endText), end > start else { continue }
            result.append(SpeechSegment(startSeconds: start, endSeconds: end))
        }
        return result
    }
}

/// Whether a whisper.cpp transcript's token times sit on the shortened `--vad` clock. Compares
/// each segment's own (original-clock) start with its first token, before and after the remap,
/// and only remaps when that makes them agree — so a whisper.cpp build that already maps token
/// times (an upstream fix) is left alone. Thresholds: whisper-timing-constants.json `vadClock`.
public enum WhisperVADClockCheck {
    public static let agreementToleranceSeconds = 0.25

    public struct Anchor: Equatable, Sendable {
        public let segmentStart: Double
        public let firstTokenStart: Double
    }

    public enum Verdict: String, Sendable { case remap, alreadyOriginal, inconclusive }

    public static func verdict(anchors: [Anchor], timeline: WhisperVADTimeline) -> Verdict {
        guard !anchors.isEmpty, !timeline.isEmpty else { return .inconclusive }
        let asIs = agreementRatio(anchors) { $0 }
        let remapped = agreementRatio(anchors) { timeline.originalSeconds(processed: $0, edge: .start) }
        if remapped > asIs { return .remap }
        if asIs >= 0.5 { return .alreadyOriginal }
        return .inconclusive
    }

    private static func agreementRatio(_ anchors: [Anchor], _ map: (Double) -> Double) -> Double {
        let agreeing = anchors.filter { abs(map($0.firstTokenStart) - $0.segmentStart) <= agreementToleranceSeconds }
        return Double(agreeing.count) / Double(anchors.count)
    }
}
