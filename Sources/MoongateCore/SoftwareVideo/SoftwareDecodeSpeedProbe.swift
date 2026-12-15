#if canImport(CDav1dShim)
import AVFoundation
import CoreMedia
import Foundation

/// How fast this Mac decodes a file, measured before playing it.
///
/// Decodes a short stretch as fast as it can, from the keyframe at or before
/// `time`, with the same decoder settings playback uses, and converts every
/// picture as playback would. While a file plays, the renderer cannot tell
/// how much head room is left (dav1d's threads work on while it waits for the
/// clock), so the question "can this Mac play it at all" is asked here.
public enum SoftwareDecodeSpeedProbe {
    public struct Result {
        public var frames: Int
        public var mediaSeconds: Double
        public var wallSeconds: Double
        /// Media seconds decoded per wall second: 1 is exactly real time.
        public var realTimeFactor: Double { wallSeconds > 0 ? mediaSeconds / wallSeconds : 0 }
    }

    /// The least head room to offer playback with. Measured on an M1 Max
    /// held back to fewer dav1d threads: files that decoded at 1.0–1.12×
    /// unpaced played with 7–45% of their frames late, 1.05× was the slowest
    /// that played with none, and from 1.5× up none were late. 1.25× leaves
    /// room for whatever else the Mac is doing.
    public static let minimumRealTimeFactor = 1.25

    /// - maximumMedia: stop after this much of the video (seconds).
    /// - maximumWall: stop after this long (seconds), once `minimumFrames` are decoded.
    /// Returns nil when the file cannot be read or decoded at all.
    public static func measure(asset: AVAsset, info: VideoTrackInfo, at time: CMTime = .zero,
                               decoder configuration: Dav1dDecoder.Configuration = .init(),
                               maximumMedia: Double = 2, maximumWall: Double = 0.5,
                               minimumFrames: Int = 24) -> Result? {
        guard let decoder = try? Dav1dDecoder(configuration),
              let source = try? AssetReaderVideoSource(asset: asset, info: info,
                                                       start: info.keyframe(atOrBefore: time) ?? time) else { return nil }
        defer { source.cancel() }
        let converter = FrameConverter(maximumBuffers: 4)
        var tags: ColorTags?
        var result = Result(frames: 0, mediaSeconds: 0, wallSeconds: 0)
        let start = DispatchTime.now().uptimeNanoseconds
        do {
            while let picture = try decoder.decodeNext(from: source) {
                if tags == nil {
                    tags = ColorTags.resolve(signalled: picture.signalledColor, container: info.formatDescription,
                                             width: picture.width, height: picture.height,
                                             contentLight: nil, mastering: nil)
                }
                _ = try converter.makeSampleBuffer(picture, tags: tags!)
                result.frames += 1
                result.mediaSeconds += (picture.duration > .zero ? picture.duration : info.frameDuration).seconds
                result.wallSeconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                if result.mediaSeconds >= maximumMedia { break }
                if result.wallSeconds >= maximumWall, result.frames >= minimumFrames { break }
            }
        } catch {
            return result.frames > 0 ? result : nil
        }
        return result.frames > 0 ? result : nil
    }
}
#endif
