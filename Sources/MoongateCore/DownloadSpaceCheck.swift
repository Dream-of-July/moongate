import Foundation
import MoongateMobileCore

/// Before a download starts: is there room on the destination disk?
///
/// The estimate is yt-dlp's own size for the chosen tier (video plus best
/// audio). The check needs `requiredFactor` times that: yt-dlp keeps the
/// separate video and audio parts until the merged file is written (about
/// twice the size at the peak), plus 10% because `filesize_approx` is an
/// estimate. When the size or the free space is unknown, nothing is checked.
public enum DownloadSpaceCheck {
    public static let requiredFactor = 2.2

    public struct Shortfall: Equatable, Sendable {
        public let required: Int64
        public let available: Int64

        public init(required: Int64, available: Int64) {
            self.required = required
            self.available = available
        }
    }

    public static func requiredBytes(estimatedBytes: Int64) -> Int64 {
        let required = (Double(max(estimatedBytes, 0)) * requiredFactor).rounded(.up)
        return required >= Double(Int64.max) ? Int64.max : Int64(required)
    }

    /// nil when there is room, when the size is unknown, or when the disk does not say how much it has.
    public static func shortfall(
        estimatedBytes: Int64?,
        destinationDirectory: URL,
        available: (URL) -> Int64? = BurnSpaceCheck.availableCapacity
    ) -> Shortfall? {
        guard let estimatedBytes, estimatedBytes > 0 else { return nil }
        let required = requiredBytes(estimatedBytes: estimatedBytes)
        guard let free = available(destinationDirectory), free < required else { return nil }
        return Shortfall(required: required, available: free)
    }

    /// The one line shown on the failed item.
    public static func message(for shortfall: Shortfall) -> String {
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return CoreL10n.t(L.Space.downloadNotEnough, format(shortfall.required), format(shortfall.available))
    }
}
