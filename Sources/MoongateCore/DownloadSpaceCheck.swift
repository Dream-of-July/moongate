import Foundation
import MoongateMobileCore

/// Before a download starts: is there room on the destination disk?
///
/// The estimate is yt-dlp's own size for the chosen tier (video plus best
/// audio), or the probed size of a direct file. A format that merges separate
/// video and audio parts needs `mergedFactor` times that: yt-dlp keeps both
/// parts until the merged file is written (about twice the size at the peak),
/// plus 10% because `filesize_approx` is an estimate. A single-file format,
/// such as a direct link's "best", needs `singleFileFactor`: the file plus the
/// same 10%. When the size or the free space is unknown, nothing is checked.
public enum DownloadSpaceCheck {
    public static let mergedFactor = 2.2
    public static let singleFileFactor = 1.1

    /// Merged formats need room for both parts; a single file only for itself.
    ///
    /// Decided by the id of the `FormatChoice` that carries the estimate, not by the
    /// selector it later resolves to: quality tiers (`bv*[height=…]+ba/…`) merge,
    /// while a direct link's "best" choice is one file, even though the stored
    /// choice "best" resolves to `bv*+ba/b` (yt-dlp falls back to the single file).
    ///
    /// A stored resolution choice other than the bare "best", such as the automatic
    /// "2160p[hevc,h264]" that `moongate-cli run` downloads, always resolves to
    /// selectors that merge video and audio, so it counts as merged too.
    public static func requiredFactor(formatID: String) -> Double {
        let merges = YtDlpEngine.expectedMediaDownloadCount(for: formatID) > 1
            || (formatID != "best" && DownloadResolution(identifier: formatID) != nil)
        return merges ? mergedFactor : singleFileFactor
    }

    public struct Shortfall: Equatable, Sendable {
        public let required: Int64
        public let available: Int64

        public init(required: Int64, available: Int64) {
            self.required = required
            self.available = available
        }
    }

    public static func requiredBytes(estimatedBytes: Int64, factor: Double) -> Int64 {
        let required = (Double(max(estimatedBytes, 0)) * factor).rounded(.up)
        return required >= Double(Int64.max) ? Int64.max : Int64(required)
    }

    /// nil when there is room, when the size is unknown, or when the disk does not say how much it has.
    public static func shortfall(
        estimatedBytes: Int64?,
        formatID: String,
        destinationDirectory: URL,
        available: (URL) -> Int64? = BurnSpaceCheck.availableCapacity
    ) -> Shortfall? {
        guard let estimatedBytes, estimatedBytes > 0 else { return nil }
        let required = requiredBytes(estimatedBytes: estimatedBytes, factor: requiredFactor(formatID: formatID))
        guard let free = available(destinationDirectory), free < required else { return nil }
        return Shortfall(required: required, available: free)
    }

    /// The one line shown on the failed item.
    public static func message(for shortfall: Shortfall) -> String {
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return CoreL10n.t(L.Space.downloadNotEnough, format(shortfall.required), format(shortfall.available))
    }
}
