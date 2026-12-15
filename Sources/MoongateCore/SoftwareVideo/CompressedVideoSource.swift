#if canImport(CDav1dShim)
import AVFoundation
import CoreMedia
import Foundation

/// Compressed AV1 samples of one video track, read with AVAssetReader in
/// passthrough mode (no decoder needed, so it works where the system has no
/// AV1 decoder). Local files only: AVAssetReader refuses network URLs.
///
/// A reader cannot jump backwards, and `reset(forReadingTimeRanges:)` is only
/// allowed after the current range was read to the end, so a seek makes a new
/// source that starts at the keyframe at or before the target.
public final class AssetReaderVideoSource: CompressedVideoSource {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    public private(set) var failure: Error?
    public let start: CMTime
    private let timeOffset: CMTime

    /// Samples stamped in the asset's time, which is what the player's clock
    /// runs in: the track's edit list is applied (see `TrackTimeline`).
    public convenience init(asset: AVAsset, info: VideoTrackInfo, start: CMTime = .zero) throws {
        try self.init(asset: asset, track: info.track, start: start, timeOffset: info.timeline.offset)
    }

    /// - start: where reading begins, in asset time. A passthrough reader
    ///   begins at the sync sample at or before it (measured), so any time
    ///   will do; a keyframe time (`VideoTrackInfo.keyframe(atOrBefore:)`)
    ///   says in advance which one that is.
    /// - timeOffset: added to every sample's timestamp. Zero leaves them in
    ///   the track's media time, which is how the reader stamps them.
    public init(asset: AVAsset, track: AVAssetTrack, start: CMTime = .zero, timeOffset: CMTime = .zero) throws {
        self.timeOffset = timeOffset
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        if start > .zero {
            reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        }
        self.start = start
        guard reader.startReading() else {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }
    }

    public func nextSample() -> CompressedSample? {
        while let buffer = output.copyNextSampleBuffer() {
            // Passthrough can deliver empty marker buffers; skip them.
            guard CMSampleBufferGetNumSamples(buffer) > 0, buffer.dataBuffer != nil else { continue }
            return CompressedSample(sampleBuffer: buffer, timeOffset: timeOffset)
        }
        if reader.status == .failed { failure = reader.error }
        return nil
    }

    public func cancel() {
        if reader.status == .reading { reader.cancelReading() }
    }

    deinit { cancel() }
}

/// How the track's own (media) time maps onto the asset's timeline.
///
/// AVAssetReader stamps passthrough samples in media time and sample cursors
/// work in media time, while the player item's clock runs in asset time. An
/// edit list makes the two differ: a file cut with `ffmpeg -ss 2.5 -c copy`
/// keeps its samples from the keyframe before the cut and tells players to
/// start 2.5 s in (measured: the reader's first sample is stamped 0, and it
/// belongs 2.5 s before the asset's start). Without this the picture would
/// run that much behind the sound.
public struct TrackTimeline: Equatable {
    /// Asset time minus media time, for the one stretch of media presented.
    public let offset: CMTime
    /// False when the edits are more than one plain stretch of media (several
    /// pieces, or a change of speed). Such a file is not offered for software
    /// playback; conversion handles it.
    public let isSupported: Bool

    public static let identity = TrackTimeline(offset: .zero, isSupported: true)

    public init(offset: CMTime, isSupported: Bool) {
        self.offset = offset
        self.isSupported = isSupported
    }

    /// - mappings: the track's segments in order, each a media range and
    ///   the asset range it is presented in; `isEmpty` marks a gap.
    public init(mappings: [(source: CMTimeRange, target: CMTimeRange, isEmpty: Bool)]) {
        let media = mappings.filter { !$0.isEmpty }
        guard let only = media.first else { self = .identity; return }
        let sameSpeed = abs((only.source.duration - only.target.duration).seconds) < 0.001
        self.init(offset: only.target.start - only.source.start, isSupported: media.count == 1 && sameSpeed)
    }

    public func assetTime(forMedia time: CMTime) -> CMTime { offset == .zero ? time : time + offset }
    public func mediaTime(forAsset time: CMTime) -> CMTime { offset == .zero ? time : time - offset }
}

/// What the renderer needs to know about the video track, loaded once.
public struct VideoTrackInfo {
    public let track: AVAssetTrack
    public let timeline: TrackTimeline
    public let naturalSize: CGSize
    public let preferredTransform: CGAffineTransform
    public let nominalFrameRate: Float
    public let minFrameDuration: CMTime
    public let formatDescription: CMFormatDescription?
    public let timeRange: CMTimeRange
    public let canProvideSampleCursors: Bool

    public var codec: FourCharCode? { formatDescription?.mediaSubType.rawValue }
    public var isAV1: Bool { codec == kCMVideoCodecType_AV1 }

    /// Frame duration, from the track's minimum duration or its nominal rate.
    public var frameDuration: CMTime {
        if minFrameDuration.isValid, minFrameDuration > .zero { return minFrameDuration }
        if nominalFrameRate > 0 { return CMTime(seconds: 1 / Double(nominalFrameRate), preferredTimescale: 90_000) }
        return CMTime(value: 1, timescale: 30)
    }

    public var frameRate: Double {
        nominalFrameRate > 0 ? Double(nominalFrameRate) : 1 / frameDuration.seconds
    }

    public static func load(_ asset: AVAsset) async throws -> VideoTrackInfo? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let (size, transform, rate, minDuration, formats, range) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration, .formatDescriptions, .timeRange)
        let cursors = try await track.load(.canProvideSampleCursors)
        let segments = try await track.load(.segments)
        let timeline = TrackTimeline(mappings: segments.map {
            ($0.timeMapping.source, $0.timeMapping.target, $0.isEmpty)
        })
        return VideoTrackInfo(track: track, timeline: timeline, naturalSize: size, preferredTransform: transform,
                              nominalFrameRate: rate, minFrameDuration: minDuration,
                              formatDescription: formats.first, timeRange: range,
                              canProvideSampleCursors: cursors)
    }

    /// The presentation time of the sync sample at or before `time`, from the
    /// track's sample table (no reading or decoding). Both in asset time; the
    /// result can be negative when the keyframe lies before an edit's start.
    /// Nil if the track cannot provide sample cursors.
    public func keyframe(atOrBefore time: CMTime) -> CMTime? {
        guard canProvideSampleCursors,
              let cursor = track.makeSampleCursor(presentationTimeStamp: timeline.mediaTime(forAsset: time)) else { return nil }
        // The cursor lands on the sample whose presentation interval holds
        // `time` (or the nearest one). Walk back in decode order to a sync sample.
        var steps = 0
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
            if cursor.stepInDecodeOrder(byCount: -1) == 0 { break }
            steps += 1
            if steps > 100_000 { return nil }
        }
        return timeline.assetTime(forMedia: cursor.presentationTimeStamp)
    }
}
#endif
