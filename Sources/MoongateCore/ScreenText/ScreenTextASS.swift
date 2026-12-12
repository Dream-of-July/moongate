import Foundation

/// The lines a burned video needs for the translations of on-screen text: one
/// more style and one positioned `Dialogue` per label. They go into the script
/// `FFmpegBurner.makeASS` writes, on a layer above the subtitles.
public enum ScreenTextASS {
    public static let styleName = "Screen"
    /// Above the subtitles (layer 0).
    public static let layer = 1

    /// The style of every label: the subtitle look (same font, fill and
    /// outline), without margins because each line is positioned.
    public static func styleLine(layout: SubtitleLayout) -> String {
        "Style: \(styleName),\(SubtitleLayout.fontName),\(layout.chineseSize),"
            + "&H\(SubtitleLayout.translationAlphaHex)\(layout.primaryColorBGRHex),&H00FFFFFF,&H00000000,&H7F000000,"
            + "0,0,0,0,100,100,0,0,1,1,0,7,0,0,0,1"
    }

    /// One line per label, in the given order. A label without text or
    /// without a duration gives none.
    public static func dialogueLines(
        for labels: [ScreenTextLabel],
        layout: SubtitleLayout,
        constants: ScreenTextConstants = .standard
    ) -> [String] {
        labels.compactMap { label in
            let lines = label.lines.map(FFmpegBurner.escapeASSText).filter { !$0.isEmpty }
            guard !lines.isEmpty, label.start.isFinite, label.end.isFinite, label.fontSize > 0,
                  centiseconds(label.end) > centiseconds(label.start) else { return nil }
            let x = Int((label.anchorX * Double(layout.playResX)).rounded())
            let y = Int((label.anchorY * Double(layout.playResY)).rounded())
            let fade = constants.labelFadeMilliseconds
            let tags = "{\\an\(label.alignment)\\pos(\(x),\(y))\\fs\(label.fontSize)\\fad(\(fade),\(fade))}"
            return "Dialogue: \(layer),\(timestamp(label.start)),\(timestamp(label.end)),\(styleName),,0,0,0,,"
                + tags + lines.joined(separator: "\\N")
        }
    }

    /// Seconds → "0:01:02.50" (ASS counts hundredths).
    static func timestamp(_ seconds: Double) -> String {
        let total = centiseconds(seconds)
        return String(format: "%d:%02d:%02d.%02d", total / 360_000, total / 6000 % 60, total / 100 % 60, total % 100)
    }

    private static func centiseconds(_ seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int((min(seconds, 359_999) * 100).rounded())
    }
}
