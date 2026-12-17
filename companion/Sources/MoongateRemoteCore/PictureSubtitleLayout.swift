import Foundation

/// How subtitles are sized when they are drawn into the picture itself, for
/// the system's small window (Picture in Picture), which shows only what the
/// player renders. The window is a fraction of the screen, so the text is set
/// against the picture's shorter side, larger than on screen; the original
/// under a translation is smaller, as in the player.
public struct PictureSubtitleLayout: Equatable, Sendable {
    public var mainFontSize: Double
    public var secondaryFontSize: Double
    /// The widest a line may be before it wraps.
    public var maxWidth: Double
    /// From the picture's bottom edge to the last line.
    public var bottomMargin: Double
    /// Between the translation and the original.
    public var lineGap: Double

    /// `scale` is the person's subtitle size (小 / 标准 / 大).
    public init(width: Double, height: Double, scale: Double = 1) {
        let short = max(min(width, height), 1)
        mainFontSize = max((short * 0.09 * scale).rounded(), 8)
        secondaryFontSize = max((mainFontSize * 0.72).rounded(), 6)
        maxWidth = max((width * 0.88).rounded(), 1)
        bottomMargin = (height * 0.06).rounded()
        lineGap = (mainFontSize * 0.2).rounded()
    }
}
