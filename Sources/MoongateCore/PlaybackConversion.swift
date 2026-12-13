import Foundation
#if canImport(VideoToolbox)
import VideoToolbox
#endif

/// "Automatic" downloads at 2K and 4K (owner's decision 2026-12-13: 4K prefers H.265).
///
/// The selector already asks for H.265 first at these sizes. Many sites (YouTube
/// among them) offer no H.265 at 4K, so the file can still arrive as AV1 or VP9,
/// which this Mac may not decode in hardware and the app then cannot show. Such a
/// file is converted to H.265 after downloading, through the normal conversion
/// path. Below 1440, and for every other format choice, nothing changes.
public enum PlaybackConversion {
    /// The short side from which a video counts as 2K/4K.
    public static let minimumShortSide = 1440

    /// Whether the task asked for "Automatic": the site's own file, in a codec
    /// this Mac plays. Exact formats and "Original" state no codec preference.
    public static func isAutomatic(outputFormat: OutputFormat, formatID: String) -> Bool {
        outputFormat == .original && !DownloadResolution.preferredCodecs(in: formatID).isEmpty
    }

    /// Whether a downloaded "Automatic" file should become H.265.
    /// - codec: as ffprobe or yt-dlp names it (av1, av01…, vp9, vp09…).
    /// - hardwareDecodes: whether this Mac decodes a normalized codec ("av1", "vp9")
    ///   in hardware.
    public static func needsConversion(
        outputFormat: OutputFormat,
        formatID: String,
        codec: String?,
        width: Int?,
        height: Int?,
        hardwareDecodes: (String) -> Bool = hardwareDecodes
    ) -> Bool {
        guard isAutomatic(outputFormat: outputFormat, formatID: formatID),
              let width, let height, min(width, height) >= minimumShortSide,
              let family = FFmpegBurner.normalizedVideoCodec(codec),
              family == "av1" || family == "vp9" else {
            return false
        }
        return !hardwareDecodes(family)
    }

    /// Hardware decoding on this Mac. VP9 counts only once the system's
    /// supplemental decoder is registered, which the app does not do, so VP9
    /// reads as not decodable (matching what the app can actually show).
    public static func hardwareDecodes(_ family: String) -> Bool {
        #if canImport(VideoToolbox)
        switch family {
        case "av1": return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        case "vp9": return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
        default: return true
        }
        #else
        return false
        #endif
    }
}
